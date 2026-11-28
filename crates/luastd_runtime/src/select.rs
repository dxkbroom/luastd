use std::cell::RefCell;
use std::future::{Future, poll_fn};
use std::pin::Pin;
use std::rc::Rc;
use std::task::{Context, Poll, Waker};

use futures_util::future::LocalBoxFuture;
use mlua::{AnyUserData, Function, Lua, MultiValue, Result, UserData};
use tokio_util::sync::CancellationToken;

use crate::LuaError;

/// One registration of a host-defined select clause.
///
/// Returning `Pending` must leave the resource available to other consumers
/// and arrange to wake the selector when progress is possible. Returning
/// `Ready` commits the operation and supplies the Lua handler's arguments.
/// A failed operation can return `Ready(Err(_))`. Polling must not reenter Lua
/// or suspend any Lua code. Dropping the wait must remove its registration.
pub trait SelectWait {
    fn poll_commit(
        self: Pin<&mut Self>,
        lua: &Lua,
        cx: &mut Context<'_>,
    ) -> Poll<Result<MultiValue>>;
}

/// Create an opaque Lua clause usable with `luastd.async.select`.
///
/// Each select creates a fresh wait from the factory. The handler runs in the
/// selecting coroutine after all registrations have been dropped.
///
/// # Errors
///
/// Returns an error if Lua cannot allocate the clause.
pub fn select_clause<W: SelectWait + 'static>(
    lua: &Lua,
    handler: Function,
    make_wait: impl Fn() -> W + 'static,
) -> Result<AnyUserData> {
    let make_wait = Rc::new(make_wait);
    make_clause(lua, handler, None, move |lua, _| {
        let make_wait = make_wait.clone();
        async move {
            let mut wait = Box::pin(make_wait());
            poll_fn(|cx| wait.as_mut().poll_commit(&lua, cx)).await
        }
    })
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum ClauseKey {
    Channel(usize),
    Job(usize),
}

type WaitFactory = dyn Fn(Lua, Branch) -> LocalBoxFuture<'static, Result<MultiValue>>;

#[derive(Clone)]
struct Clause {
    handler: Function,
    key: Option<ClauseKey>,
    make_wait: Rc<WaitFactory>,
}

impl UserData for Clause {}

pub(crate) fn make_clause<F>(
    lua: &Lua,
    handler: Function,
    key: Option<ClauseKey>,
    make_wait: impl Fn(Lua, Branch) -> F + 'static,
) -> Result<AnyUserData>
where
    F: Future<Output = Result<MultiValue>> + 'static,
{
    lua.create_userdata(Clause {
        handler,
        key,
        make_wait: Rc::new(move |lua, branch| Box::pin(make_wait(lua, branch))),
    })
}

struct Selection {
    token: CancellationToken,
    winner: RefCell<Option<(usize, MultiValue)>>,
    waker: RefCell<Option<Waker>>,
}

#[derive(Clone)]
pub(crate) struct Branch {
    selection: Rc<Selection>,
    index: usize,
}

impl Branch {
    pub(crate) fn try_commit(&self, args: impl FnOnce() -> MultiValue) -> bool {
        let mut winner = self.selection.winner.borrow_mut();
        if winner.is_some() || self.selection.token.is_cancelled() {
            return false;
        }
        *winner = Some((self.index, args()));
        drop(winner);
        if let Some(waker) = self.selection.waker.borrow_mut().take() {
            waker.wake();
        }
        true
    }
}

pub(crate) async fn wait(
    lua: Lua,
    token: CancellationToken,
    handles: Vec<AnyUserData>,
    unbiased: bool,
) -> Result<(Option<Function>, MultiValue)> {
    if handles.is_empty() {
        return Err(LuaError::new("InvalidArgument", "select needs at least one clause").into());
    }
    let mut keys = std::collections::HashSet::new();
    let mut clauses = Vec::with_capacity(handles.len());
    for handle in handles {
        let clause = handle
            .borrow::<Clause>()
            .map_err(|_| LuaError::new("InvalidArgument", "select expects SelectClause values"))?;
        if let Some(key) = clause.key
            && !keys.insert(key)
        {
            return Err(LuaError::new("IllegalState", "duplicate select clause source").into());
        }
        clauses.push(clause.clone());
    }
    if unbiased {
        fastrand::shuffle(&mut clauses);
    }
    let selection = Rc::new(Selection {
        token: token.clone(),
        winner: RefCell::default(),
        waker: RefCell::default(),
    });
    let mut waits = clauses
        .iter()
        .enumerate()
        .map(|(index, clause)| {
            (clause.make_wait)(
                lua.clone(),
                Branch {
                    selection: selection.clone(),
                    index,
                },
            )
        })
        .collect::<Vec<_>>();
    let choose = poll_fn(|cx| {
        selection.waker.replace(Some(cx.waker().clone()));
        if let Some((index, args)) = selection.winner.borrow_mut().take() {
            return Poll::Ready(Ok((index, args)));
        }
        for (index, wait) in waits.iter_mut().enumerate() {
            if let Poll::Ready(result) = wait.as_mut().poll(cx) {
                return Poll::Ready(result.map(|args| (index, args)));
            }
        }
        Poll::Pending
    });
    let result = tokio::select! {
        biased;
        () = token.cancelled() => return Ok((None, MultiValue::new())),
        result = choose => result?,
    };
    Ok((Some(clauses[result.0].handler.clone()), result.1))
}
