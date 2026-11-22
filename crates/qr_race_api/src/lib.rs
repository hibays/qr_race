//! HTTP + WebSocket transport. The hub owns every rule; this layer owns bytes,
//! status codes and fan-out.

mod dto;
mod error;
mod routes;
mod ws;

use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;

use axum::Router;
use axum::routing::{get, post};
use qr_race_core::{RoomAddress, UserId};
use qr_race_hub::{AuthError, AuthService, Clock, Hub, RoomEvent, Session, generate_token};
use tokio::sync::broadcast;
use tower_http::cors::CorsLayer;

use crate::error::ApiError;

/// Hard caps on in-memory credentials. Expiry is enforced on use
/// (`session_user` / `consume_ticket`); the maps are swept for expired entries
/// only when they reach the cap, so a busy client cannot grow either without
/// limit while the common path stays O(1).
const MAX_SESSIONS: usize = 4096;
const MAX_TICKETS: usize = 4096;
/// A room that never gets an event socket is closed after this grace period;
/// otherwise abandoned rooms would fill `MAX_ACTIVE_ROOMS` permanently. Only
/// rooms that were lit/entered are scheduled — dark inventory rooms are meant
/// to be activated later and are not swept.
const ROOM_IDLE_GRACE: Duration = Duration::from_secs(300);

/// A one-shot ticket for the WebSocket upgrade. Browsers cannot set an
/// Authorization header on a WebSocket, and a session id in a URL would leak
/// into logs and referrers, so the URL carries a 60-second single-use ticket.
struct WsTicket {
    user_id: UserId,
    expires_at_ms: u64,
}

struct RoomPresence {
    generation: u64,
    sockets: HashSet<u64>,
}

/// Everything one server process shares between connections.
pub struct AppState {
    auth: Mutex<AuthService>,
    hub: Mutex<Hub>,
    sessions: RwLock<HashMap<String, Session>>,
    /// (expires_at_ms, session id) index so eviction at the cap can pick the
    /// session closest to expiry in O(log n) instead of scanning the map.
    session_expiry: Mutex<BTreeSet<(u64, String)>>,
    tickets: Mutex<HashMap<String, WsTicket>>,
    /// Same index for tickets; `consume_ticket` removes the exact key in O(log n).
    ticket_expiry: Mutex<BTreeSet<(u64, String)>>,
    events: Mutex<HashMap<RoomAddress, broadcast::Sender<RoomEvent>>>,
    room_sockets: Mutex<HashMap<RoomAddress, RoomPresence>>,
    next_socket: AtomicU64,
    clock: Arc<dyn Clock>,
}

impl AppState {
    pub fn new(clock: Arc<dyn Clock>) -> Arc<Self> {
        Self::with_hub(clock.clone(), Hub::new(clock))
    }

    /// Builds state around an already-loaded hub (for persistent servers).
    pub fn with_hub(clock: Arc<dyn Clock>, hub: Hub) -> Arc<Self> {
        Arc::new(Self {
            auth: Mutex::new(AuthService::new(clock.clone())),
            hub: Mutex::new(hub),
            sessions: RwLock::new(HashMap::new()),
            session_expiry: Mutex::new(BTreeSet::new()),
            tickets: Mutex::new(HashMap::new()),
            ticket_expiry: Mutex::new(BTreeSet::new()),
            events: Mutex::new(HashMap::new()),
            room_sockets: Mutex::new(HashMap::new()),
            next_socket: AtomicU64::new(1),
            clock,
        })
    }

    pub fn room_socket_opened(&self, address: &RoomAddress, generation: u64) -> Option<u64> {
        // Validate against the hub while holding its lock: an idle cleanup must
        // not close the room between this check and the presence registration.
        // Lock order here and in `close_room_if_idle` is hub -> room_sockets.
        let hub = self.hub.lock().expect("hub lock");
        if hub.room_epoch(address) != Some(generation) {
            return None;
        }
        let socket_id = self.next_socket.fetch_add(1, Ordering::Relaxed);
        let mut sockets = self.room_sockets.lock().expect("room sockets lock");
        let Some(presence) = sockets.get_mut(address) else {
            sockets.insert(
                address.clone(),
                RoomPresence {
                    generation,
                    sockets: HashSet::from([socket_id]),
                },
            );
            return Some(socket_id);
        };
        if generation < presence.generation {
            return None;
        }
        if generation > presence.generation {
            presence.generation = generation;
            presence.sockets.clear();
        }
        presence.sockets.insert(socket_id);
        Some(socket_id)
    }

    /// Closes a room that acquired no live socket during its grace period.
    /// A socket that connected and left has already closed it via
    /// `room_socket_closed`, and a recreated room has a different generation.
    pub fn close_room_if_idle(&self, address: &RoomAddress, generation: u64) {
        let mut hub = self.hub.lock().expect("hub lock");
        if hub.room_epoch(address) != Some(generation) {
            return;
        }
        // Check presence while the hub is still locked, matching the lock
        // order of `room_socket_opened`. A socket that registers after this
        // check sees the new epoch and refuses the connection.
        if self.room_is_live(address) {
            return;
        }
        let _ = hub.close_room(address);
        self.events.lock().expect("events lock").remove(address);
    }

    /// Schedules the idle-room cleanup for a freshly created room.
    pub fn schedule_idle_cleanup(self: &Arc<Self>, address: &RoomAddress) {
        let Some(generation) = self.room_epoch(address) else {
            return;
        };
        let state = self.clone();
        let address = address.clone();
        tokio::spawn(async move {
            tokio::time::sleep(ROOM_IDLE_GRACE).await;
            state.close_room_if_idle(&address, generation);
        });
    }

    /// Drops one socket. A socket from an older incarnation of the same address
    /// must not close a room that has since been recreated.
    pub fn room_socket_closed(&self, address: &RoomAddress, generation: u64, socket_id: u64) {
        let last = {
            let mut sockets = self.room_sockets.lock().expect("room sockets lock");
            let Some(presence) = sockets.get_mut(address) else {
                return;
            };
            if presence.generation != generation {
                return;
            }
            presence.sockets.remove(&socket_id);
            if presence.sockets.is_empty() {
                sockets.remove(address);
                true
            } else {
                false
            }
        };
        if !last {
            return;
        }
        let mut hub = self.hub.lock().expect("hub lock");
        if hub.room_epoch(address) != Some(generation) {
            return;
        }
        let _ = hub.close_room(address);
        self.events.lock().expect("events lock").remove(address);
    }

    pub fn room_epoch(&self, address: &RoomAddress) -> Option<u64> {
        self.hub.lock().expect("hub lock").room_epoch(address)
    }

    pub fn room_is_live(&self, address: &RoomAddress) -> bool {
        self.room_sockets
            .lock()
            .expect("room sockets lock")
            .get(address)
            .is_some_and(|presence| !presence.sockets.is_empty())
    }
    /// Registers a user out of band (admin provisioning).
    pub fn provision(
        &self,
        user_id: UserId,
        token: &str,
        totp_secret_base32: &str,
    ) -> Result<(), AuthError> {
        self.provision_as(user_id, token, totp_secret_base32, false)
    }

    pub fn provision_as(
        &self,
        user_id: UserId,
        token: &str,
        totp_secret_base32: &str,
        admin: bool,
    ) -> Result<(), AuthError> {
        self.auth
            .lock()
            .expect("auth lock")
            .provision_as(user_id, token, totp_secret_base32, admin)
    }

    pub(crate) fn is_admin(&self, user: &UserId) -> bool {
        self.auth.lock().expect("auth lock").is_admin(user)
    }

    pub(crate) fn now_ms(&self) -> u64 {
        self.clock.now_ms()
    }

    /// Resolves a bearer session id to its user, refusing expired sessions.
    pub(crate) fn session_user(&self, session_id: &str) -> Result<UserId, ApiError> {
        let session = {
            let sessions = self.sessions.read().expect("sessions lock");
            sessions.get(session_id).cloned()
        }
        .ok_or_else(|| ApiError::Unauthorized("unknown session".into()))?;

        if session.is_expired(self.now_ms()) {
            return Err(ApiError::Unauthorized("session expired".into()));
        }
        Ok(session.user_id)
    }

    /// Stores a freshly issued session. At the cap, expired sessions are
    /// removed first; if still full, the one closest to expiry is evicted.
    pub(crate) fn store_session(&self, session: Session) {
        let mut sessions = self.sessions.write().expect("sessions lock");
        let mut expiry = self.session_expiry.lock().expect("session expiry lock");
        if sessions.len() >= MAX_SESSIONS {
            let now = self.now_ms();
            while expiry
                .iter()
                .next()
                .is_some_and(|(expires_at_ms, _)| *expires_at_ms <= now)
            {
                let (_, id) = expiry.pop_first().expect("peeked entry");
                sessions.remove(&id);
            }
            while sessions.len() >= MAX_SESSIONS {
                let Some((_, id)) = expiry.pop_first() else {
                    break;
                };
                sessions.remove(&id);
            }
        }
        expiry.insert((session.expires_at_ms, session.id.clone()));
        sessions.insert(session.id.clone(), session);
    }

    /// Number of provisioned accounts, used to cap guest invitations.
    pub(crate) fn account_count(&self) -> usize {
        self.auth.lock().expect("auth lock").account_count()
    }

    /// Issues a single-use ticket for a WebSocket upgrade.
    pub(crate) fn issue_ticket(&self, user_id: UserId) -> (String, u64) {
        let ticket = generate_token();
        let now = self.now_ms();
        let expires_at_ms = now.saturating_add(60_000);
        let mut tickets = self.tickets.lock().expect("ticket lock");
        let mut expiry = self.ticket_expiry.lock().expect("ticket expiry lock");
        // Same lazy pruning as sessions: expiry is enforced in `consume_ticket`,
        // so the sweep is only needed once the cap is reached.
        if tickets.len() >= MAX_TICKETS {
            while expiry
                .iter()
                .next()
                .is_some_and(|(expires_at_ms, _)| *expires_at_ms <= now)
            {
                let (_, id) = expiry.pop_first().expect("peeked entry");
                tickets.remove(&id);
            }
            while tickets.len() >= MAX_TICKETS {
                let Some((_, id)) = expiry.pop_first() else {
                    break;
                };
                tickets.remove(&id);
            }
        }
        expiry.insert((expires_at_ms, ticket.clone()));
        tickets.insert(
            ticket.clone(),
            WsTicket {
                user_id,
                expires_at_ms,
            },
        );
        (ticket, expires_at_ms)
    }

    /// Consumes a ticket. Consumption happens before the expiry check, so an
    /// expired ticket cannot be tried twice either.
    pub(crate) fn consume_ticket(&self, ticket: &str) -> Result<UserId, ApiError> {
        let entry = {
            let mut tickets = self.tickets.lock().expect("ticket lock");
            tickets.remove(ticket)
        }
        .ok_or_else(|| ApiError::Unauthorized("unknown or used ticket".into()))?;
        self.ticket_expiry
            .lock()
            .expect("ticket expiry lock")
            .remove(&(entry.expires_at_ms, ticket.to_string()));
        if self.now_ms() >= entry.expires_at_ms {
            return Err(ApiError::Unauthorized("ticket expired".into()));
        }
        Ok(entry.user_id)
    }

    pub(crate) fn subscribe(&self, address: &RoomAddress) -> broadcast::Receiver<RoomEvent> {
        let mut channels = self.events.lock().expect("event lock");
        channels
            .entry(address.clone())
            .or_insert_with(|| broadcast::channel(128).0)
            .subscribe()
    }

    pub(crate) fn publish(&self, address: &RoomAddress, events: &[RoomEvent]) {
        if events.is_empty() {
            return;
        }
        let channels = self.events.lock().expect("event lock");
        if let Some(sender) = channels.get(address) {
            for event in events {
                // No subscribers is not an error: rooms can be empty.
                let _ = sender.send(event.clone());
            }
        }
    }
}

pub fn router(state: Arc<AppState>) -> Router {
    Router::new()
        .route("/v1/health", get(routes::health))
        .route("/v1/auth", post(routes::auth))
        .route("/v1/ws-ticket", post(routes::ws_ticket))
        .route("/v1/lobby", get(routes::lobby))
        .route("/v1/rooms", post(routes::create_room))
        .route("/v1/rooms/open", post(routes::open_room))
        .route("/v1/rooms/pin", post(routes::set_pin))
        .route("/v1/rooms/start-by-pin", post(routes::start_by_pin))
        .route("/v1/room/by-pin", get(routes::by_pin))
        .route("/v1/room", get(routes::room_view))
        .route("/v1/room/light", post(routes::light))
        .route("/v1/room/join", post(routes::join))
        .route("/v1/room/enter", post(routes::enter))
        .route("/v1/room/guest", post(routes::guest))
        .route("/v1/room/leave", post(routes::leave))
        .route("/v1/room/promote", post(routes::promote))
        .route("/v1/room/demote", post(routes::demote))
        .route("/v1/room/relay", post(routes::relay))
        .route("/v1/room/relay/heartbeat", post(routes::relay_heartbeat))
        .route("/v1/room/events", get(ws::room_events))
        // The Flutter web build is served from a different origin than the API.
        .layer(CorsLayer::permissive())
        .with_state(state)
}

pub async fn serve(state: Arc<AppState>, listener: tokio::net::TcpListener) -> std::io::Result<()> {
    axum::serve(listener, router(state)).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use qr_race_core::Capital;
    use qr_race_hub::ManualClock;

    fn address() -> RoomAddress {
        RoomAddress::new(Capital::Tokyo, "A", "1B", "103").unwrap()
    }

    #[test]
    fn events_fan_out_to_subscribers() {
        let state = AppState::new(Arc::new(ManualClock::new(0)));
        let address = address();
        let mut receiver = state.subscribe(&address);

        let event = RoomEvent::RoomLit {
            address: address.clone(),
        };
        state.publish(&address, std::slice::from_ref(&event));

        assert_eq!(receiver.try_recv().unwrap(), event);
    }

    #[test]
    fn publishing_without_subscribers_is_harmless() {
        let state = AppState::new(Arc::new(ManualClock::new(0)));
        let address = address();
        state.publish(
            &address,
            &[RoomEvent::RoomLit {
                address: address.clone(),
            }],
        );
    }

    #[test]
    fn an_old_socket_cannot_close_a_recreated_room() {
        let state = AppState::new(Arc::new(ManualClock::new(0)));
        let address = address();
        let host = UserId("u-1".into());
        {
            let mut hub = state.hub.lock().expect("hub");
            hub.create_room(address.clone(), host.clone()).unwrap();
            hub.light_room(&host, &address).unwrap();
        }
        let old_epoch = state.room_epoch(&address).unwrap();
        let old_socket = state
            .room_socket_opened(&address, old_epoch)
            .expect("old socket");

        {
            let mut hub = state.hub.lock().expect("hub");
            hub.close_room(&address).unwrap();
            hub.create_room(address.clone(), host.clone()).unwrap();
            hub.light_room(&host, &address).unwrap();
        }
        let new_epoch = state.room_epoch(&address).unwrap();
        assert_ne!(new_epoch, old_epoch);
        let new_socket = state
            .room_socket_opened(&address, new_epoch)
            .expect("new socket");
        assert!(
            state.room_socket_opened(&address, old_epoch).is_none(),
            "late old-generation socket must be rejected"
        );

        state.room_socket_closed(&address, old_epoch, old_socket);
        assert!(
            state.hub.lock().expect("hub").room_exists(&address),
            "old socket must not close the new room"
        );

        state.room_socket_closed(&address, new_epoch, new_socket);
        assert!(!state.hub.lock().expect("hub").room_exists(&address));
    }

    #[test]
    fn an_idle_room_without_sockets_is_closed() {
        let state = AppState::new(Arc::new(ManualClock::new(0)));
        let address = address();
        let epoch = {
            let mut hub = state.hub.lock().expect("hub");
            hub.create_room(address.clone(), UserId("u-1".into()))
                .unwrap();
            hub.room_epoch(&address).unwrap()
        };
        state.close_room_if_idle(&address, epoch);
        assert!(!state.hub.lock().expect("hub").room_exists(&address));
    }

    #[test]
    fn an_idle_cleanup_keeps_a_room_with_a_live_socket() {
        let state = AppState::new(Arc::new(ManualClock::new(0)));
        let address = address();
        let epoch = {
            let mut hub = state.hub.lock().expect("hub");
            hub.create_room(address.clone(), UserId("u-1".into()))
                .unwrap();
            hub.room_epoch(&address).unwrap()
        };
        let socket = state.room_socket_opened(&address, epoch).unwrap();
        state.close_room_if_idle(&address, epoch);
        assert!(state.hub.lock().expect("hub").room_exists(&address));
        state.room_socket_closed(&address, epoch, socket);
        assert!(!state.hub.lock().expect("hub").room_exists(&address));
    }

    #[test]
    fn an_idle_cleanup_ignores_a_recreated_room() {
        let state = AppState::new(Arc::new(ManualClock::new(0)));
        let address = address();
        let host = UserId("u-1".into());
        let old_epoch = {
            let mut hub = state.hub.lock().expect("hub");
            hub.create_room(address.clone(), host.clone()).unwrap();
            hub.room_epoch(&address).unwrap()
        };
        {
            let mut hub = state.hub.lock().expect("hub");
            hub.close_room(&address).unwrap();
            hub.create_room(address.clone(), host).unwrap();
        }
        state.close_room_if_idle(&address, old_epoch);
        assert!(state.hub.lock().expect("hub").room_exists(&address));
    }

    #[test]
    fn at_the_cap_the_session_closest_to_expiry_is_evicted() {
        let state = AppState::new(Arc::new(ManualClock::new(0)));
        let user = UserId("u-cap".into());
        for i in 0..MAX_SESSIONS {
            state.store_session(Session {
                id: format!("s-{i}"),
                user_id: user.clone(),
                created_at_ms: 0,
                expires_at_ms: 1_000 + i as u64,
            });
        }
        assert!(state.session_user("s-0").is_ok());

        state.store_session(Session {
            id: "s-new".into(),
            user_id: user.clone(),
            created_at_ms: 0,
            expires_at_ms: 999_999,
        });

        assert!(state.session_user("s-0").is_err(), "oldest expiry evicted");
        assert!(state.session_user("s-1").is_ok());
        assert!(state.session_user("s-new").is_ok());
    }

    #[test]
    fn ticket_eviction_and_consumption_keep_the_expiry_index_in_sync() {
        let state = AppState::new(Arc::new(ManualClock::new(1_000)));
        let user = UserId("u-cap".into());
        for _ in 0..MAX_TICKETS {
            state.issue_ticket(user.clone());
        }
        let oldest = state
            .ticket_expiry
            .lock()
            .expect("ticket expiry")
            .iter()
            .next()
            .unwrap()
            .clone();
        state.issue_ticket(user.clone());
        assert!(
            !state
                .tickets
                .lock()
                .expect("tickets")
                .contains_key(&oldest.1)
        );
        assert_eq!(state.tickets.lock().expect("tickets").len(), MAX_TICKETS);
        assert_eq!(
            state.ticket_expiry.lock().expect("ticket expiry").len(),
            MAX_TICKETS
        );

        let (ticket, _) = state.issue_ticket(user);
        state.consume_ticket(&ticket).expect("fresh ticket");
        assert_eq!(
            state.tickets.lock().expect("tickets").len(),
            MAX_TICKETS - 1
        );
        assert_eq!(
            state.ticket_expiry.lock().expect("ticket expiry").len(),
            MAX_TICKETS - 1
        );
    }

    #[test]
    fn a_socket_cannot_register_for_a_closed_room() {
        let state = AppState::new(Arc::new(ManualClock::new(0)));
        let address = address();
        let epoch = {
            let mut hub = state.hub.lock().expect("hub");
            hub.create_room(address.clone(), UserId("u-1".into()))
                .unwrap();
            hub.room_epoch(&address).unwrap()
        };
        {
            let mut hub = state.hub.lock().expect("hub");
            hub.close_room(&address).unwrap();
        }
        assert!(state.room_socket_opened(&address, epoch).is_none());
        assert!(!state.room_is_live(&address));
    }

    #[test]
    fn tickets_are_single_use_and_expire() {
        let clock = ManualClock::new(1_000);
        let state = AppState::new(Arc::new(clock.clone()));
        let user = UserId("u-1".into());

        let (ticket, expires_at_ms) = state.issue_ticket(user.clone());
        assert_eq!(expires_at_ms, 61_000);
        assert_eq!(state.consume_ticket(&ticket).unwrap(), user);
        assert!(state.consume_ticket(&ticket).is_err(), "single use");

        let (ticket, _) = state.issue_ticket(user);
        clock.advance(60_000);
        assert!(state.consume_ticket(&ticket).is_err(), "expired");
    }
}
