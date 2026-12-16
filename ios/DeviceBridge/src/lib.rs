//! Original Mirage adapter over the MIT-licensed, revision-pinned idevice library.
//! Every connection and borrowed DVT channel lives on one dedicated OS thread.
//! No pairing data, coordinates, or upstream errors are logged.

use idevice::{
    IdeviceError, RsdService,
    dvt::{location_simulation::LocationSimulationClient, remote_server::RemoteServerClient},
    remote_pairing::{RemotePairingClient, RpPairingFile, RpPairingSocket},
    rsd::RsdHandshake,
};
use sha2::{Digest, Sha256};
use std::{
    ffi::{CStr, c_char},
    future::Future,
    net::{IpAddr, SocketAddr, SocketAddrV6},
    sync::atomic::{AtomicU64, Ordering},
    sync::mpsc::{SyncSender, sync_channel},
    thread::JoinHandle,
    time::Duration,
};
use tokio::sync::{
    Mutex,
    mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel},
};
use zeroize::Zeroizing;

mod tls_tunnel;

const OK: i32 = 0;
const INVALID_ARGUMENT: i32 = 1;
const INVALID_PAIRING: i32 = 2;
const NOT_CONNECTED: i32 = 3;
const CONNECTION_FAILED: i32 = 4;
const WRITE_FAILED: i32 = 5;
const CLEAR_FAILED: i32 = 6;
const TIMED_OUT: i32 = 7;
const ALREADY_CONNECTED: i32 = 8;
const WORKER_UNAVAILABLE: i32 = 9;
const PAIRING_REJECTED: i32 = 10;
const DEVELOPER_SERVICE_UNAVAILABLE: i32 = 11;
const OPERATION_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_PAIRING_BYTES: usize = 1024 * 1024;

// Only the opt-in direct diagnostic entry point may return these fixed codes.
// Preserve the historical status for every other caller. No raw errors, IPs,
// handshake data or diagnostic state are stored on a handle or in a log.
mod diagnostic {
    use super::{CONNECTION_FAILED, IdeviceError};
    use std::io::ErrorKind;

    pub const CREATE: i32 = 110;
    pub const BIND: i32 = 120;
    pub const FIRST: i32 = 130;
    pub const HANDSHAKE: i32 = 140;
    pub const SESSION: i32 = 150;
    pub const SECOND: i32 = 160;
    pub const SECURE: i32 = 170;
    pub const DISCOVERY: i32 = 180;
    pub const SERVICE: i32 = 190;
    pub const RESPONSE: i32 = 200;
    pub const CHANNEL: i32 = 210;

    // The opening request does not use the pairing record. Do not turn an
    // interrupted exchange or a decoding error into a credential rejection.
    pub fn handshake(error: IdeviceError, started: bool) -> i32 {
        HANDSHAKE + match error {
            IdeviceError::Socket(e) => match e.kind() {
                ErrorKind::PermissionDenied => 4,
                ErrorKind::TimedOut => 7,
                _ if started => 5,
                ErrorKind::UnexpectedEof => 1,
                ErrorKind::ConnectionReset | ErrorKind::ConnectionAborted => 2,
                ErrorKind::BrokenPipe | ErrorKind::WriteZero => 3,
                _ => 9,
            },
            IdeviceError::Json(_) => 6,
            IdeviceError::Timeout => 7,
            IdeviceError::UnexpectedResponse(_) => 8,
            _ => 0,
        }
    }

    pub fn socket(stage: i32, kind: ErrorKind) -> i32 {
        stage + match kind {
            ErrorKind::ConnectionRefused => 1,
            ErrorKind::PermissionDenied => 2,
            ErrorKind::AddrNotAvailable => 3,
            ErrorKind::AddrInUse => 4,
            ErrorKind::NetworkUnreachable | ErrorKind::HostUnreachable => 5,
            ErrorKind::ConnectionReset | ErrorKind::ConnectionAborted => 6,
            ErrorKind::TimedOut => 7,
            _ => 0,
        }
    }

    pub fn label(status: i32, stage: i32) -> i32 {
        if status == CONNECTION_FAILED { stage } else { status }
    }

    pub fn legacy(status: i32) -> i32 {
        match status {
            CREATE..=CHANNEL => CONNECTION_FAILED,
            _ => status,
        }
    }
}

// Record only whether the first read returned data. Never inspect, copy or
// log response bytes. Stop observing as soon as the first byte arrives.
mod opening {
    use super::{RemotePairingClient, RpPairingSocket, diagnostic};
    use std::{
        io,
        pin::Pin,
        sync::atomic::{AtomicBool, Ordering},
        task::{Context, Poll},
    };
    use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

    pub(super) struct Observed<'a, S> {
        stream: S,
        first_read: Option<&'a AtomicBool>,
    }

    impl<S> std::fmt::Debug for Observed<'_, S> {
        fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("Mirage stream [private]")
        }
    }

    impl<S: AsyncRead + Unpin> AsyncRead for Observed<'_, S> {
        fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>)
            -> Poll<io::Result<()>>
        {
            let before = buf.filled().len();
            let result = Pin::new(&mut self.stream).poll_read(cx, buf);
            if buf.filled().len() > before {
                if let Some(marker) = self.first_read.take() {
                    marker.store(true, Ordering::Relaxed);
                }
            }
            result
        }
    }

    impl<S: AsyncWrite + Unpin> AsyncWrite for Observed<'_, S> {
        fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8])
            -> Poll<io::Result<usize>>
        {
            Pin::new(&mut self.stream).poll_write(cx, buf)
        }
        fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
            Pin::new(&mut self.stream).poll_flush(cx)
        }
        fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
            Pin::new(&mut self.stream).poll_shutdown(cx)
        }
    }

    pub(super) async fn start<S: idevice::ReadWrite>(
        stream: S, marker: &AtomicBool,
    ) -> Result<RemotePairingClient<RpPairingSocket<Observed<'_, S>>>, i32> {
        let observed = Observed { stream, first_read: Some(marker) };
        let mut client = RemotePairingClient::new(RpPairingSocket::new(observed), "Mirage");
        client.attempt_pair_verify().await
            .map_err(|error| diagnostic::handshake(error, marker.load(Ordering::Relaxed)))?;
        Ok(client)
    }
}

#[derive(Clone, Copy, Eq, PartialEq)]
struct Endpoint {
    socket: SocketAddr,
    same_phone: bool,
}

impl Endpoint {
    fn parse(host: &str, port: u16, scope: u32, same_phone: bool) -> Option<Self> {
        let ip: IpAddr = host.parse().ok()?;
        if same_phone && (ip.is_unspecified() || ip.is_multicast() || ip.is_loopback()) {
            return None;
        }
        let socket = match ip {
            IpAddr::V4(v4) if scope == 0 && (!same_phone || !v4.is_broadcast()) => {
                SocketAddr::new(ip, port)
            }
            IpAddr::V6(v6)
                if (!same_phone && scope == 0)
                    || (same_phone
                        && v6.to_ipv4_mapped().is_none()
                        && v6.is_unicast_link_local() == (scope > 0)) =>
            {
                SocketAddr::V6(SocketAddrV6::new(v6, port, 0, scope))
            }
            _ => return None,
        };
        Some(Self { socket, same_phone })
    }

    async fn connect(self, port: u16, stage: i32) -> Result<tokio::net::TcpStream, i32> {
        let mut remote = self.socket;
        remote.set_port(port);
        if !self.same_phone {
            return tokio::net::TcpStream::connect(remote)
                .await
                .map_err(|_| CONNECTION_FAILED);
        }
        // Bind anew for both connections. If Wi-Fi changed since Bonjour, a
        // stale target address must never turn into a connection to another host.
        let socket = if remote.is_ipv4() {
            tokio::net::TcpSocket::new_v4()
        } else {
            tokio::net::TcpSocket::new_v6()
        }
        .map_err(|error| diagnostic::socket(diagnostic::CREATE, error.kind()))?;
        let mut local = remote;
        local.set_port(0);
        socket.bind(local)
            .map_err(|error| diagnostic::socket(diagnostic::BIND, error.kind()))?;
        socket.connect(remote).await
            .map_err(|error| diagnostic::socket(stage, error.kind()))
    }
}

// No Debug derive: a pairing record contains private keys.
struct Provider {
    endpoint: Endpoint,
    pairing: RpPairingFile,
    pairing_digest: [u8; 32],
}

impl std::fmt::Debug for Provider {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Mirage device provider [private]")
    }
}

/// Parse only the explicitly imported Remote Pairing schema. The upstream parser
/// tolerates an incorrectly typed alt_irk and logs its dictionary, so validate
/// directly and erase the temporary private-key Data buffer on every exit.
fn parse_pairing(bytes: &[u8]) -> Result<RpPairingFile, i32> {
    if bytes.is_empty() || bytes.len() > MAX_PAIRING_BYTES {
        return Err(INVALID_PAIRING);
    }
    let mut values: plist::Dictionary = plist::from_bytes(bytes).map_err(|_| INVALID_PAIRING)?;
    let private_bytes = Zeroizing::new(
        values
            .remove("private_key")
            .and_then(|v| v.into_data())
            .ok_or(INVALID_PAIRING)?,
    );
    if ["HostID", "SystemBUID", "HostCertificate", "HostPrivateKey"]
        .iter()
        .any(|key| values.contains_key(*key))
    {
        return Err(INVALID_PAIRING);
    }
    let private_seed: &[u8; 32] = private_bytes
        .as_slice()
        .try_into()
        .map_err(|_| INVALID_PAIRING)?;
    let e_private_key = ed25519_dalek::SigningKey::from_bytes(private_seed);
    let public_bytes = values
        .remove("public_key")
        .and_then(|v| v.into_data())
        .ok_or(INVALID_PAIRING)?;
    let public_bytes: &[u8; 32] = public_bytes
        .as_slice()
        .try_into()
        .map_err(|_| INVALID_PAIRING)?;
    let e_public_key =
        ed25519_dalek::VerifyingKey::from_bytes(public_bytes).map_err(|_| INVALID_PAIRING)?;
    if e_private_key.verifying_key() != e_public_key {
        return Err(INVALID_PAIRING);
    }
    let identifier = values
        .remove("identifier")
        .and_then(|v| v.into_string())
        .ok_or(INVALID_PAIRING)?;
    if identifier.trim().is_empty() || identifier.len() > 256 {
        return Err(INVALID_PAIRING);
    }
    let alt_irk = match values.remove("alt_irk") {
        None => None,
        Some(plist::Value::Data(bytes)) if bytes.len() == 16 => Some(bytes),
        Some(_) => return Err(INVALID_PAIRING),
    };
    Ok(RpPairingFile {
        e_private_key,
        e_public_key,
        identifier,
        alt_irk,
    })
}

enum Command {
    Connect {
        endpoint: Endpoint,
        pairing: Zeroizing<Vec<u8>>,
    },
    Set {
        latitude: f64,
        longitude: f64,
    },
    Clear,
    Shutdown,
}

struct Request {
    command: Command,
    reply: SyncSender<i32>,
}

/// Opaque ABI object. Callers may submit commands from any thread; no idevice
/// object ever leaves the worker. Destruction requires exclusive ownership.
pub struct MirageDeviceBridge {
    sender: UnboundedSender<Request>,
    thread: Option<JoinHandle<()>>,
}

impl MirageDeviceBridge {
    fn request(&self, command: Command) -> i32 {
        let (reply, receiver) = sync_channel(1);
        if self.sender.send(Request { command, reply }).is_err() {
            return WORKER_UNAVAILABLE;
        }
        receiver.recv().unwrap_or(WORKER_UNAVAILABLE)
    }
}

async fn bounded<T>(
    operation: impl Future<Output = Result<T, IdeviceError>>,
    failure: i32,
) -> Result<T, i32> {
    match tokio::time::timeout(OPERATION_TIMEOUT, operation).await {
        Ok(Ok(value)) => Ok(value),
        Ok(Err(_)) => Err(failure),
        Err(_) => Err(TIMED_OUT),
    }
}

async fn bounded_status<T>(operation: impl Future<Output = Result<T, i32>>) -> Result<T, i32> {
    tokio::time::timeout(OPERATION_TIMEOUT, operation)
        .await
        .unwrap_or(Err(TIMED_OUT))
}

// Mirage has one phone-output destination. A retired worker can outlive its
// Swift transport while a replacement worker is already sending a new point.
static NEXT_CONNECTION: AtomicU64 = AtomicU64::new(1);
static LAST_LOCATION_WRITER: Mutex<Option<u64>> = Mutex::const_new(None);

#[derive(Clone, Copy, Eq, PartialEq)]
enum LocationAction {
    Set,
    Clear,
    Close,
}

async fn update_location(
    writers: &Mutex<Option<u64>>,
    connection: u64,
    action: LocationAction,
    operation: impl Future<Output = Result<(), IdeviceError>>,
) -> Result<(), i32> {
    // Hold the lock through the wire operation. Ownership checks alone would
    // allow an old clear to land after another worker's successful set.
    let mut writer = writers.lock().await;
    if action == LocationAction::Close && *writer != Some(connection) {
        return Ok(());
    }
    if action == LocationAction::Set {
        // A send can reach the phone even if its reply is lost.
        *writer = Some(connection);
        return bounded(operation, WRITE_FAILED).await;
    }
    // Explicit recovery must work after a failed write, reconnection or launch.
    bounded(operation, CLEAR_FAILED).await?;
    *writer = None;
    Ok(())
}

fn service_failure(error: IdeviceError) -> i32 {
    match error {
        IdeviceError::ServiceNotFound
        | IdeviceError::DeveloperModeNotEnabled
        | IdeviceError::ImageNotMounted => DEVELOPER_SERVICE_UNAVAILABLE,
        _ => CONNECTION_FAILED,
    }
}

/// The remote server and its borrowed LocationSimulationClient intentionally
/// remain local to this async scope. A failed/expired operation drops the entire
/// connection; reusing a partially consumed DVT response would be unsafe.
async fn connected(
    provider: &Provider,
    initial: Request,
    receiver: &mut UnboundedReceiver<Request>,
) -> bool {
    let transport = bounded_status(async {
        let stream = provider
            .endpoint
            .connect(provider.endpoint.socket.port(), diagnostic::FIRST)
            .await?;
        let started = std::sync::atomic::AtomicBool::new(false);
        let mut client = opening::start(stream, &started).await?;
        // Deliberately do not call connect(): it silently falls back to PIN setup.
        let mut credentials = provider.pairing.clone();
        client
            .validate_pairing(&mut credentials)
            .await
            .map_err(|_| PAIRING_REJECTED)?;
        let tunnel_port = client
            .create_tcp_listener()
            .await
            .map_err(|_| diagnostic::SESSION)?;
        if tunnel_port == 0 {
            return Err(diagnostic::SESSION);
        }
        let tunnel_stream = provider.endpoint.connect(tunnel_port, diagnostic::SECOND).await?;
        let (tunnel, info) = tls_tunnel::connect(tunnel_stream, client.encryption_key())
            .await
            .map_err(|status| diagnostic::label(status, diagnostic::SECURE))?;
        let rsd_port = info.rsd_port;
        let mut adapter =
            idevice::tcp::adapter::Adapter::new(Box::new(tunnel), info.client_ip, info.server_ip);
        adapter.set_mss(info.mtu.min(8192) - 60);
        Ok((adapter.to_async_handle(), rsd_port))
    })
    .await;
    let (mut adapter, rsd_port) = match transport {
        Ok(transport) => transport,
        Err(status) => {
            let _ = initial.reply.send(status);
            return false;
        }
    };
    let connection = bounded_status(async {
        let stream = adapter
            .connect(rsd_port)
            .await
            .map_err(|_| diagnostic::DISCOVERY)?;
        let mut handshake = RsdHandshake::new(stream)
            .await
            .map_err(|_| diagnostic::DISCOVERY)?;
        let mut server = RemoteServerClient::connect_rsd(&mut adapter, &mut handshake)
            .await
            .map_err(|e| diagnostic::label(service_failure(e), diagnostic::SERVICE))?;
        server.read_message(0).await
            .map_err(|e| diagnostic::label(service_failure(e), diagnostic::RESPONSE))?;
        Ok(server)
    })
    .await;
    let mut server = match connection {
        Ok(server) => server,
        Err(status) => {
            let _ = initial.reply.send(status);
            let _ = tokio::time::timeout(OPERATION_TIMEOUT, adapter.close()).await;
            return false;
        }
    };
    let channel = bounded(
        LocationSimulationClient::new(&mut server),
        diagnostic::CHANNEL,
    )
    .await;
    let mut location = match channel {
        Ok(channel) => channel,
        Err(status) => {
            let _ = initial.reply.send(status);
            let _ = tokio::time::timeout(OPERATION_TIMEOUT, adapter.close()).await;
            return false;
        }
    };
    let connection_id = NEXT_CONNECTION.fetch_add(1, Ordering::Relaxed);

    // A clear after failure/relaunch reconnects and clears the device. It never
    // sends a position first and never silently resumes the previous route.
    if matches!(initial.command, Command::Clear) {
        let result = update_location(
            &LAST_LOCATION_WRITER,
            connection_id,
            LocationAction::Clear,
            location.clear(),
        )
        .await;
        let status = result.as_ref().err().copied().unwrap_or(OK);
        let _ = initial.reply.send(status);
        if result.is_err() {
            drop(location);
            drop(server);
            let _ = tokio::time::timeout(OPERATION_TIMEOUT, adapter.close()).await;
            return false;
        }
    } else {
        let _ = initial.reply.send(OK);
    }

    let shutdown = loop {
        let Some(request) = receiver.recv().await else {
            break true;
        };
        let (status, failed) = match request.command {
            Command::Set {
                latitude,
                longitude,
            } => {
                let result = update_location(
                    &LAST_LOCATION_WRITER,
                    connection_id,
                    LocationAction::Set,
                    location.set(latitude, longitude),
                )
                .await;
                (
                    result.as_ref().err().copied().unwrap_or(OK),
                    result.is_err(),
                )
            }
            Command::Clear => {
                let result = update_location(
                    &LAST_LOCATION_WRITER,
                    connection_id,
                    LocationAction::Clear,
                    location.clear(),
                )
                .await;
                (
                    result.as_ref().err().copied().unwrap_or(OK),
                    result.is_err() || provider.endpoint.same_phone,
                )
            }
            Command::Connect { endpoint, pairing } => {
                // Same configuration can be re-used after a successful Stop.
                // Replacing credentials/endpoint cannot interrupt an active session.
                let same = endpoint == provider.endpoint
                    && <[u8; 32]>::from(Sha256::digest(&*pairing)) == provider.pairing_digest;
                (if same { OK } else { ALREADY_CONNECTED }, false)
            }
            Command::Shutdown => {
                // Best effort only. The app must retain its recovery marker;
                // destruction does not prove restoration of real location.
                let status = update_location(
                    &LAST_LOCATION_WRITER,
                    connection_id,
                    LocationAction::Close,
                    location.clear(),
                )
                .await
                .err()
                .unwrap_or(OK);
                let _ = request.reply.send(status);
                break true;
            }
        };
        let _ = request.reply.send(status);
        if failed {
            break false;
        }
    };
    drop(location);
    drop(server);
    let _ = tokio::time::timeout(OPERATION_TIMEOUT, adapter.close()).await;
    shutdown
}

async fn worker(mut receiver: UnboundedReceiver<Request>) {
    let mut provider: Option<Provider> = None;
    while let Some(request) = receiver.recv().await {
        let Request { command, reply } = request;
        match command {
            Command::Connect { endpoint, pairing } => {
                match parse_pairing(&pairing) {
                    Ok(parsed) => {
                        provider = Some(Provider {
                            endpoint,
                            pairing: parsed,
                            pairing_digest: Sha256::digest(&*pairing).into(),
                        })
                    }
                    Err(_) => {
                        let _ = reply.send(INVALID_PAIRING);
                        continue;
                    }
                }
                // Erase the temporary serialized credential before networking.
                drop(pairing);
                let initial = Request {
                    command: Command::Connect {
                        endpoint,
                        pairing: Zeroizing::new(Vec::new()),
                    },
                    reply,
                };
                if connected(provider.as_ref().unwrap(), initial, &mut receiver).await {
                    return;
                }
            }
            Command::Clear => {
                if let Some(provider) = provider.as_ref() {
                    if provider.endpoint.same_phone {
                        // Clear needs a fresh DNS-SD selection after a dropped direct link.
                        let _ = reply.send(NOT_CONNECTED);
                        continue;
                    }
                    if connected(
                        provider,
                        Request {
                            command: Command::Clear,
                            reply,
                        },
                        &mut receiver,
                    )
                    .await
                    {
                        return;
                    }
                } else {
                    let _ = reply.send(NOT_CONNECTED);
                }
            }
            Command::Set { .. } => {
                let _ = reply.send(NOT_CONNECTED);
            }
            Command::Shutdown => {
                let _ = reply.send(OK);
                return;
            }
        }
    }
}

fn valid_coordinate(latitude: f64, longitude: f64) -> bool {
    latitude.is_finite()
        && longitude.is_finite()
        && (-90.0..=90.0).contains(&latitude)
        && (-180.0..=180.0).contains(&longitude)
}

#[unsafe(no_mangle)]
pub extern "C" fn mirage_device_create() -> *mut MirageDeviceBridge {
    let (sender, receiver) = unbounded_channel();
    let thread = match std::thread::Builder::new()
        .name("MirageDeviceTransport".into())
        .spawn(move || {
            let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            else {
                return;
            };
            runtime.block_on(worker(receiver));
        }) {
        Ok(thread) => thread,
        Err(_) => return std::ptr::null_mut(),
    };
    Box::into_raw(Box::new(MirageDeviceBridge {
        sender,
        thread: Some(thread),
    }))
}

/// # Safety
/// All pointers must remain valid for this call; host must be NUL terminated.
/// Pairing bytes are copied into zeroizing memory, never retained by pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mirage_device_connect(
    handle: *mut MirageDeviceBridge,
    host: *const c_char,
    remote_pairing_port: u16,
    pairing_bytes: *const u8,
    pairing_size: usize,
) -> i32 {
    diagnostic::legacy(unsafe {
        connect_input(
            handle,
            host,
            remote_pairing_port,
            0,
            false,
            pairing_bytes,
            pairing_size,
        )
    })
}

/// Connect only to the same IP used for the source socket on this iPhone.
/// # Safety
/// Same pointer and lifetime requirements as mirage_device_connect.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mirage_device_connect_local(
    handle: *mut MirageDeviceBridge,
    host: *const c_char,
    remote_pairing_port: u16,
    scope_id: u32,
    pairing_bytes: *const u8,
    pairing_size: usize,
) -> i32 {
    diagnostic::legacy(unsafe {
        mirage_device_connect_local_report(
            handle, host, remote_pairing_port, scope_id, pairing_bytes, pairing_size,
        )
    })
}

/// The same operation, with a fixed stage code instead of generic status 4.
/// # Safety
/// Same pointer and lifetime requirements as mirage_device_connect_local.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mirage_device_connect_local_report(
    handle: *mut MirageDeviceBridge,
    host: *const c_char,
    remote_pairing_port: u16,
    scope_id: u32,
    pairing_bytes: *const u8,
    pairing_size: usize,
) -> i32 {
    unsafe {
        connect_input(
            handle,
            host,
            remote_pairing_port,
            scope_id,
            true,
            pairing_bytes,
            pairing_size,
        )
    }
}

unsafe fn connect_input(
    handle: *mut MirageDeviceBridge,
    host: *const c_char,
    remote_pairing_port: u16,
    scope: u32,
    same_phone: bool,
    pairing_bytes: *const u8,
    pairing_size: usize,
) -> i32 {
    if handle.is_null()
        || host.is_null()
        || pairing_bytes.is_null()
        || pairing_size == 0
        || pairing_size > MAX_PAIRING_BYTES
        || remote_pairing_port == 0
    {
        return INVALID_ARGUMENT;
    }
    let endpoint = match unsafe { CStr::from_ptr(host) }
        .to_str()
        .ok()
        .and_then(|s| Endpoint::parse(s, remote_pairing_port, scope, same_phone))
    {
        Some(endpoint) => endpoint,
        None => return INVALID_ARGUMENT,
    };
    let pairing =
        Zeroizing::new(unsafe { std::slice::from_raw_parts(pairing_bytes, pairing_size) }.to_vec());
    unsafe { &*handle }.request(Command::Connect { endpoint, pairing })
}

/// # Safety
/// handle must be live and cannot be destroyed during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mirage_device_set(
    handle: *mut MirageDeviceBridge,
    latitude: f64,
    longitude: f64,
) -> i32 {
    if handle.is_null() || !valid_coordinate(latitude, longitude) {
        return INVALID_ARGUMENT;
    }
    unsafe { &*handle }.request(Command::Set {
        latitude,
        longitude,
    })
}

/// # Safety
/// handle must be live and cannot be destroyed during this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mirage_device_clear(handle: *mut MirageDeviceBridge) -> i32 {
    if handle.is_null() {
        return INVALID_ARGUMENT;
    }
    diagnostic::legacy(unsafe { &*handle }.request(Command::Clear))
}

/// # Safety
/// Exclusive ownership is required. Do not use the handle after this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mirage_device_destroy(handle: *mut MirageDeviceBridge) {
    if handle.is_null() {
        return;
    }
    let mut bridge = unsafe { Box::from_raw(handle) };
    bridge.request(Command::Shutdown);
    if let Some(thread) = bridge.thread.take() {
        let _ = thread.join();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn dropping_a_connected_worker_without_a_write_or_after_clear_sends_nothing() {
        let writers = Mutex::new(None);
        let events = std::cell::RefCell::new(Vec::new());
        let record = |event| {
            let events = &events;
            async move {
                events.borrow_mut().push(event);
                Ok(())
            }
        };
        update_location(&writers, 1, LocationAction::Close, record("close"))
            .await
            .unwrap();
        assert!(events.borrow().is_empty());
        update_location(&writers, 1, LocationAction::Set, record("set"))
            .await
            .unwrap();
        update_location(&writers, 1, LocationAction::Clear, record("clear"))
            .await
            .unwrap();
        update_location(&writers, 1, LocationAction::Close, record("close"))
            .await
            .unwrap();
        assert_eq!(*events.borrow(), ["set", "clear"]);
    }

    #[tokio::test]
    async fn lost_reply_retains_recovery_and_explicit_clear_works_on_a_new_worker() {
        let writers = Mutex::new(None);
        let lost = || async { Err(IdeviceError::NoEstablishedConnection) };
        assert_eq!(
            update_location(&writers, 1, LocationAction::Set, lost()).await,
            Err(WRITE_FAILED)
        );
        assert_eq!(
            update_location(&writers, 1, LocationAction::Close, lost()).await,
            Err(CLEAR_FAILED)
        );
        assert_eq!(*writers.lock().await, Some(1));
        update_location(&writers, 2, LocationAction::Clear, async { Ok(()) })
            .await
            .unwrap();
        assert_eq!(*writers.lock().await, None);
    }

    #[tokio::test]
    async fn retired_worker_cannot_clear_a_replacement_workers_location() {
        let writers = Mutex::new(None);
        update_location(&writers, 1, LocationAction::Set, async { Ok(()) })
            .await
            .unwrap();
        update_location(&writers, 2, LocationAction::Set, async { Ok(()) })
            .await
            .unwrap();
        update_location(&writers, 1, LocationAction::Close, async {
            panic!("retired cleanup sent")
        })
        .await
        .unwrap();
        assert_eq!(*writers.lock().await, Some(2));
        update_location(&writers, 2, LocationAction::Close, async { Ok(()) })
            .await
            .unwrap();
        assert_eq!(*writers.lock().await, None);
    }

    #[tokio::test]
    async fn pending_close_finishes_before_the_next_workers_set() {
        let writers = &Mutex::new(Some(1));
        let (started, closing) = tokio::sync::oneshot::channel();
        let (finish, finished) = tokio::sync::oneshot::channel();
        let closing_worker = update_location(writers, 1, LocationAction::Close, async {
            started.send(()).unwrap();
            finished.await.unwrap();
            Ok(())
        });
        let next_worker = async {
            closing.await.unwrap();
            assert!(writers.try_lock().is_err());
            finish.send(()).unwrap();
            update_location(writers, 2, LocationAction::Set, async { Ok(()) }).await
        };
        let (closed, set) = tokio::join!(closing_worker, next_worker);
        closed.unwrap();
        set.unwrap();
        assert_eq!(*writers.lock().await, Some(2));
    }

    #[test]
    fn direct_endpoints_validate_v6_interface_and_reject_nonunicast_inputs() {
        assert!(Endpoint::parse("fe80::1", 12000, 0, true).is_none());
        let v6 = Endpoint::parse("fe80::1", 12000, 7, true).unwrap();
        assert_eq!(v6.socket, "[fe80::1%7]:12000".parse().unwrap());
        assert!(Endpoint::parse("::ffff:192.0.2.1", 12000, 0, true).is_none());
        assert!(Endpoint::parse("224.0.0.1", 12000, 0, true).is_none());
        assert!(Endpoint::parse("192.0.2.1", 12000, 7, true).is_none());
        assert!(Endpoint::parse("0.0.0.0", 12000, 0, true).is_none());
    }

    #[tokio::test]
    async fn direct_socket_uses_the_selected_local_address_as_source_and_destination() {
        // Loopback is injected into the socket helper as a host-only fixture.
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let endpoint = Endpoint {
            socket: address,
            same_phone: true,
        };
        let outgoing = endpoint.connect(address.port(), diagnostic::FIRST).await.unwrap();
        let (_, incoming) = listener.accept().await.unwrap();
        assert_eq!(outgoing.local_addr().unwrap().ip(), address.ip());
        assert_eq!(incoming.ip(), address.ip());
        let stale = Endpoint::parse("192.0.2.215", address.port(), 0, true).unwrap();
        let failed = stale.connect(address.port(), diagnostic::FIRST).await.unwrap_err();
        assert_eq!(failed / 10, diagnostic::BIND / 10);
        assert_eq!(diagnostic::legacy(failed), CONNECTION_FAILED);
    }

    #[test]
    fn fixed_stage_codes_keep_existing_status_and_discard_error_details() {
        use std::io::ErrorKind;
        for status in 0..=DEVELOPER_SERVICE_UNAVAILABLE {
            assert_eq!(diagnostic::legacy(status), status);
            let tagged = diagnostic::label(status, diagnostic::SECURE);
            assert_eq!(diagnostic::legacy(tagged), status);
            if status != CONNECTION_FAILED { assert_eq!(tagged, status); }
        }
        for (kind, offset) in [
            (ErrorKind::ConnectionRefused, 1), (ErrorKind::PermissionDenied, 2),
            (ErrorKind::AddrNotAvailable, 3), (ErrorKind::AddrInUse, 4),
            (ErrorKind::NetworkUnreachable, 5), (ErrorKind::HostUnreachable, 5),
            (ErrorKind::ConnectionReset, 6), (ErrorKind::ConnectionAborted, 6),
            (ErrorKind::TimedOut, 7), (ErrorKind::Other, 0),
        ] {
            for stage in [diagnostic::CREATE, diagnostic::BIND, diagnostic::FIRST, diagnostic::SECOND] {
                let status = diagnostic::socket(stage, kind);
                assert_eq!(status, stage + offset);
                assert_eq!(diagnostic::legacy(status), CONNECTION_FAILED);
            }
        }
        for stage in [140, 150, 170, 180, 190, 200, 210] {
            assert_eq!(diagnostic::legacy(stage), CONNECTION_FAILED);
        }
    }

    #[tokio::test]
    async fn opening_distinguishes_no_reply_from_a_partial_reply_and_decode_errors() {
        use std::sync::atomic::AtomicBool;
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        async fn exchange(reply: &[u8]) -> i32 {
            let (socket, mut peer) = tokio::io::duplex(1024);
            let marker = AtomicBool::new(false);
            let serve = async {
                let mut header = [0u8; 11];
                peer.read_exact(&mut header).await.unwrap();
                assert_eq!(&header[..9], b"RPPairing");
                let size = u16::from_be_bytes([header[9], header[10]]);
                peer.read_exact(&mut vec![0; usize::from(size)]).await.unwrap();
                peer.write_all(reply).await.unwrap();
                peer.shutdown().await.unwrap();
            };
            let (outcome, ()) = tokio::join!(opening::start(socket, &marker), serve);
            outcome.err().unwrap_or(OK)
        }

        fn frame(json: &[u8]) -> Vec<u8> {
            let mut bytes = b"RPPairing".to_vec();
            bytes.extend_from_slice(&(json.len() as u16).to_be_bytes());
            bytes.extend_from_slice(json);
            bytes
        }
        assert_eq!(exchange(b"").await, 141);
        assert_eq!(exchange(b"R").await, 145);
        assert_eq!(exchange(&frame(b"{}")[..12]).await, 145);
        assert_eq!(exchange(&frame(b"{")).await, 146);
        assert_eq!(exchange(&frame(b"{}")).await, 148);
        let good = br#"{"message":{"plain":{"_0":{"response":{"_1":{"handshake":{"_0":{}}}}}}}}"#;
        assert_eq!(exchange(&frame(good)).await, OK);
        assert_eq!(exchange(b"").await, 141);
    }

    #[test]
    fn opening_drops_underlying_error_strings_and_preserves_legacy_codes() {
        use std::io::{Error, ErrorKind};
        for (kind, started, expected) in [
            (ErrorKind::UnexpectedEof, false, 141),
            (ErrorKind::ConnectionReset, false, 142),
            (ErrorKind::ConnectionAborted, false, 142),
            (ErrorKind::BrokenPipe, false, 143),
            (ErrorKind::WriteZero, false, 143),
            (ErrorKind::PermissionDenied, false, 144),
            (ErrorKind::ConnectionReset, true, 145),
            (ErrorKind::TimedOut, false, 147),
            (ErrorKind::Other, false, 149),
        ] {
            let failure = IdeviceError::Socket(Error::new(kind, "discard this string"));
            assert_eq!(diagnostic::handshake(failure, started), expected);
        }
        assert_eq!(diagnostic::handshake(IdeviceError::Timeout, false), 147);
        assert_eq!(diagnostic::handshake(IdeviceError::NotFound, false), 140);
        for code in 140..=149 {
            assert_eq!(diagnostic::legacy(code), CONNECTION_FAILED);
        }
    }

    fn synthetic_pairing() -> plist::Dictionary {
        let private = ed25519_dalek::SigningKey::from_bytes(&[7; 32]);
        let mut values = plist::Dictionary::new();
        values.insert(
            "private_key".into(),
            plist::Value::Data(private.to_bytes().to_vec()),
        );
        values.insert(
            "public_key".into(),
            plist::Value::Data(private.verifying_key().to_bytes().to_vec()),
        );
        values.insert(
            "identifier".into(),
            plist::Value::String("MirageSyntheticFixture".into()),
        );
        values
    }

    fn xml(values: plist::Dictionary) -> Zeroizing<Vec<u8>> {
        let mut bytes = Zeroizing::new(Vec::new());
        plist::Value::Dictionary(values)
            .to_writer_xml(&mut *bytes)
            .unwrap();
        bytes
    }

    #[test]
    fn accepts_remote_pairing_xml_and_binary_with_matching_keys() {
        let mut values = synthetic_pairing();
        values.insert("alt_irk".into(), plist::Value::Data(vec![3; 16]));
        let serialized = xml(values.clone());
        let parsed = parse_pairing(&serialized).unwrap();
        assert_eq!(parsed.identifier, "MirageSyntheticFixture");
        assert_eq!(parsed.alt_irk.as_ref().map(Vec::len), Some(16));
        let mut binary = Zeroizing::new(Vec::new());
        plist::Value::Dictionary(values)
            .to_writer_binary(&mut *binary)
            .unwrap();
        assert!(parse_pairing(&binary).is_ok());
        assert!(parse_pairing(&xml(synthetic_pairing())).is_ok());
    }

    #[test]
    fn rejects_missing_wrong_type_and_wrong_length_credentials() {
        for key in ["public_key", "private_key", "identifier"] {
            let mut values = synthetic_pairing();
            values.remove(key);
            assert!(matches!(parse_pairing(&xml(values)), Err(INVALID_PAIRING)));
        }
        for key in ["public_key", "private_key"] {
            for value in [
                plist::Value::Data(vec![0; 31]),
                plist::Value::Data(vec![0; 33]),
                plist::Value::String("not-data".into()),
            ] {
                let mut values = synthetic_pairing();
                values.insert(key.into(), value);
                assert!(matches!(parse_pairing(&xml(values)), Err(INVALID_PAIRING)));
            }
        }
        for value in [
            plist::Value::String(" \t\n ".into()),
            plist::Value::String("x".repeat(257)),
            plist::Value::String("é".repeat(129)),
            plist::Value::Data(vec![1]),
        ] {
            let mut values = synthetic_pairing();
            values.insert("identifier".into(), value);
            assert!(matches!(parse_pairing(&xml(values)), Err(INVALID_PAIRING)));
        }
        for value in [
            plist::Value::Data(vec![0; 15]),
            plist::Value::Data(vec![0; 17]),
            plist::Value::String("not-data".into()),
        ] {
            let mut values = synthetic_pairing();
            values.insert("alt_irk".into(), value);
            assert!(matches!(parse_pairing(&xml(values)), Err(INVALID_PAIRING)));
        }
    }

    #[test]
    fn rejects_mismatched_keys_and_classic_or_mixed_records() {
        let mut values = synthetic_pairing();
        let another = ed25519_dalek::SigningKey::from_bytes(&[8; 32]);
        values.insert(
            "public_key".into(),
            plist::Value::Data(another.verifying_key().to_bytes().to_vec()),
        );
        assert!(matches!(parse_pairing(&xml(values)), Err(INVALID_PAIRING)));
        for key in ["HostID", "SystemBUID", "HostCertificate", "HostPrivateKey"] {
            let mut values = synthetic_pairing();
            values.insert(
                key.into(),
                plist::Value::String("synthetic-classic-field".into()),
            );
            assert!(matches!(parse_pairing(&xml(values)), Err(INVALID_PAIRING)));
            let mut classic = plist::Dictionary::new();
            classic.insert(
                key.into(),
                plist::Value::String("synthetic-classic-field".into()),
            );
            assert!(matches!(parse_pairing(&xml(classic)), Err(INVALID_PAIRING)));
        }
    }

    #[test]
    fn tracing_is_compiled_out_including_credential_format_arguments() {
        assert_eq!(
            tracing::level_filters::STATIC_MAX_LEVEL,
            tracing::level_filters::LevelFilter::OFF
        );
        let evaluated = std::cell::Cell::new(false);
        tracing::error!(
            credential = {
                evaluated.set(true);
                "synthetic-private-data"
            }
        );
        assert!(!evaluated.get());
    }

    #[test]
    fn developer_prerequisite_errors_have_fixed_actionable_status() {
        assert_eq!(
            service_failure(IdeviceError::ServiceNotFound),
            DEVELOPER_SERVICE_UNAVAILABLE
        );
        assert_eq!(
            service_failure(IdeviceError::DeveloperModeNotEnabled),
            DEVELOPER_SERVICE_UNAVAILABLE
        );
        assert_eq!(
            service_failure(IdeviceError::ImageNotMounted),
            DEVELOPER_SERVICE_UNAVAILABLE
        );
        assert_eq!(
            service_failure(IdeviceError::NoEstablishedConnection),
            CONNECTION_FAILED
        );
    }

    #[test]
    fn validates_coordinates_before_transport() {
        for (lat, lon) in [
            (f64::NAN, 0.0),
            (0.0, f64::INFINITY),
            (90.01, 0.0),
            (0.0, -180.01),
        ] {
            assert!(!valid_coordinate(lat, lon));
        }
        assert!(valid_coordinate(-90.0, 180.0));
    }

    #[test]
    fn disconnected_commands_cannot_succeed() {
        let handle = mirage_device_create();
        assert!(!handle.is_null());
        unsafe {
            assert_eq!(mirage_device_set(handle, 32.0, -110.0), NOT_CONNECTED);
            assert_eq!(mirage_device_clear(handle), NOT_CONNECTED);
            mirage_device_destroy(handle);
        }
    }

    #[test]
    fn malformed_pairing_is_rejected_without_networking() {
        let handle = mirage_device_create();
        assert!(!handle.is_null());
        let invalid = b"not a pairing record";
        unsafe {
            assert_eq!(
                mirage_device_connect(
                    handle,
                    c"127.0.0.1".as_ptr(),
                    49152,
                    invalid.as_ptr(),
                    invalid.len()
                ),
                INVALID_PAIRING
            );
            assert_eq!(mirage_device_clear(handle), NOT_CONNECTED);
            mirage_device_destroy(handle);
        }
    }

    #[test]
    fn null_handles_and_out_of_range_requests_are_rejected() {
        unsafe {
            assert_eq!(
                mirage_device_set(std::ptr::null_mut(), 0.0, 0.0),
                INVALID_ARGUMENT
            );
            assert_eq!(mirage_device_clear(std::ptr::null_mut()), INVALID_ARGUMENT);
            mirage_device_destroy(std::ptr::null_mut());
        }
    }
}
