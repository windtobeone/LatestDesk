use std::{
    net::SocketAddr,
    sync::Arc,
    time::Duration,
    convert::TryFrom,
};
use bytes::{Bytes, BytesMut};
use log::info;
use protobuf::Message as _;
use quinn::{ClientConfig, Endpoint, Connection, SendStream, RecvStream, IdleTimeout};
use rustls::client::{ServerCertVerifier, ServerCertVerified};
use rustls::Certificate;
use tokio::sync::mpsc;
use tokio_util::codec::{Decoder, Encoder};
use crate::ResultType;

pub const QUIC_ALPN_V2: &[u8] = b"rustdesk-quic-v2";
pub const QUIC_ALPN_V1: &[u8] = b"rustdesk-quic-v1";
pub const QUIC_V2_MEDIA_SUFFIX: &str = "#q2m";
pub const QUIC_V2_BULK_SUFFIX: &str = "#q2b";
pub const QUIC_V2_PAIR_ACK: &[u8; 4] = b"Q2PR";
const QUIC_V2_LANE_HELLO: &[u8; 4] = b"Q2OK";
const QUIC_V2_LANE_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(4);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum QuicLane {
    /// Primary stream (Stream 0): auth, mouse, keyboard, cursor, TestDelay, misc. Priority +10.
    Control,
    /// Dedicated media stream (#q2m): VideoFrame, AudioFrame, SwitchDisplay. Priority 0.
    Media,
    /// Dedicated bulk stream (#q2b): Clipboard, MultiClipboards, Cliprdr, FileAction/Response. Priority -10.
    Bulk,
}

impl QuicLane {
    #[inline]
    fn lane_id(self) -> u8 {
        match self {
            QuicLane::Control => 0,
            QuicLane::Media => 1,
            QuicLane::Bulk => 2,
        }
    }

    #[inline]
    fn priority(self) -> i32 {
        match self {
            QuicLane::Control => 10,
            QuicLane::Media => 0,
            QuicLane::Bulk => -10,
        }
    }

    #[inline]
    fn relay_suffix(self) -> Option<&'static str> {
        match self {
            QuicLane::Control => None,
            QuicLane::Media => Some(QUIC_V2_MEDIA_SUFFIX),
            QuicLane::Bulk => Some(QUIC_V2_BULK_SUFFIX),
        }
    }
}

struct AuxQuicLane {
    send: SendStream,
    recv: RecvStream,
    read_buf: BytesMut,
    scratch: Vec<u8>,
    send_enc: crate::tcp::Encrypt,
    recv_enc: crate::tcp::Encrypt,
}

fn try_decode_framed_packet(
    read_buf: &mut BytesMut,
    mut key: Option<&mut crate::tcp::Encrypt>,
    max_packet_length: usize,
    tolerate_kcp_ctrl: bool,
) -> Option<Result<BytesMut, std::io::Error>> {
    let mut codec = crate::net::FrameBoundedCodec::default();
    loop {
        match codec.decode(read_buf) {
            Ok(Some(mut data)) => {
                let len = data.len();
                if len > max_packet_length {
                    return Some(Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        format!(
                            "QUIC packet length {} exceeds limit {}",
                            len, max_packet_length
                        ),
                    )));
                }
                if let Some(encrypt) = key.as_deref_mut() {
                    if let Err(e) = encrypt.dec(&mut data) {
                        if tolerate_kcp_ctrl && len <= 256 {
                            log::debug!(
                                "🧹 [NATIVE-QUIC-RECV] 容错跳过底层未加密 KCP 控制/ACK包: len={} B, error: {:?}",
                                len,
                                e
                            );
                            continue;
                        }
                        log::error!(
                            "❌ [NATIVE-QUIC-RECV] QUIC 真实加密画面帧解密失败! cipher_len={} B, error: {:?}",
                            len,
                            e
                        );
                        return Some(Err(e));
                    }
                    log::debug!(
                        "✅ [NATIVE-QUIC-RECV] QUIC frame decrypted successfully: cipher_len={} B -> plain_len={} B",
                        len,
                        data.len()
                    );
                } else {
                    log::debug!(
                        "🔍 [NATIVE-QUIC-RECV] Read {} framed unencrypted bytes from QUIC endpoint",
                        data.len()
                    );
                }
                return Some(Ok(data));
            }
            Ok(None) => return None,
            Err(e) => {
                log::error!("❌ [NATIVE-QUIC-RECV] FrameBoundedCodec decode error: {:?}", e);
                read_buf.clear();
                return Some(Err(e));
            }
        }
    }
}

async fn establish_aux_quic_lane(
    conn: Connection,
    lane: QuicLane,
    base_uuid: String,
    licence_key: String,
    mut send_enc: crate::tcp::Encrypt,
    mut recv_enc: crate::tcp::Encrypt,
) -> Option<AuxQuicLane> {
    let suffix = lane.relay_suffix()?;
    let lane_uuid = format!("{}{}", base_uuid, suffix);

    let (mut send, mut recv) = match tokio::time::timeout(
        QUIC_V2_LANE_HANDSHAKE_TIMEOUT,
        conn.open_bi(),
    )
    .await
    {
        Ok(Ok(pair)) => pair,
        _ => return None,
    };
    let _ = send.set_priority(lane.priority());

    let mut req = crate::rendezvous_proto::RendezvousMessage::new();
    req.set_request_relay(crate::rendezvous_proto::RequestRelay {
        uuid: lane_uuid.clone(),
        licence_key,
        ..Default::default()
    });
    let req_bytes = req.write_to_bytes().ok()?;
    if tokio::time::timeout(QUIC_V2_LANE_HANDSHAKE_TIMEOUT, send.write_all(&req_bytes))
        .await
        .ok()
        .and_then(|r| r.ok())
        .is_none()
    {
        return None;
    }

    // Wait for hbbr's 4-byte pair ACK (`Q2PR`). If the peer is TCP/KCP/v1 and never opens
    // auxiliary sub-streams, this times out or hits EOF and we quietly stay on Stream 0.
    let mut ack = [0u8; 4];
    if tokio::time::timeout(QUIC_V2_LANE_HANDSHAKE_TIMEOUT, recv.read_exact(&mut ack))
        .await
        .ok()
        .and_then(|r| r.ok())
        .is_none()
    {
        let _ = send.finish().await;
        return None;
    }
    if &ack != QUIC_V2_PAIR_ACK {
        let _ = send.finish().await;
        return None;
    }

    // Exchange an encrypted lane hello (`Q2OK`) to verify symmetric lane key derivation and framing.
    let hello_ct = Bytes::from(send_enc.enc(QUIC_V2_LANE_HELLO));
    let mut codec = crate::bytes_codec::BytesCodec::new();
    let mut hello_frame = BytesMut::new();
    codec.encode(hello_ct, &mut hello_frame).ok()?;
    if tokio::time::timeout(QUIC_V2_LANE_HANDSHAKE_TIMEOUT, send.write_all(&hello_frame))
        .await
        .ok()
        .and_then(|r| r.ok())
        .is_none()
    {
        return None;
    }

    let mut read_buf = BytesMut::new();
    let mut scratch = vec![0u8; 65536];
    let deadline = tokio::time::Instant::now() + QUIC_V2_LANE_HANDSHAKE_TIMEOUT;
    loop {
        if let Some(res) = try_decode_framed_packet(&mut read_buf, Some(&mut recv_enc), 4096, false) {
            match res {
                Ok(plain) if plain.as_ref() == QUIC_V2_LANE_HELLO => break,
                _ => return None,
            }
        }
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return None;
        }
        match tokio::time::timeout(remaining, recv.read(&mut scratch)).await {
            Ok(Ok(Some(n))) => read_buf.extend_from_slice(&scratch[..n]),
            _ => return None,
        }
    }

    info!(
        "🚀 [NATIVE-QUIC-V2] Auxiliary {:?} lane active (uuid={}, priority={})",
        lane,
        lane_uuid,
        lane.priority()
    );
    Some(AuxQuicLane {
        send,
        recv,
        read_buf,
        scratch,
        send_enc,
        recv_enc,
    })
}

struct SkipServerVerification;

impl ServerCertVerifier for SkipServerVerification {
    fn verify_server_cert(
        &self,
        _end_entity: &Certificate,
        _intermediates: &[Certificate],
        _server_name: &rustls::ServerName,
        _scts: &mut dyn Iterator<Item = &[u8]>,
        _ocsp_response: &[u8],
        _now: std::time::SystemTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        Ok(ServerCertVerified::assertion())
    }
}

#[inline(always)]
pub fn normalize_tls_sni(server_name: &str) -> &str {
    let clean_name = server_name
        .trim()
        .trim_start_matches("https://")
        .trim_start_matches("http://")
        .trim_start_matches("wss://")
        .trim_start_matches("ws://");
    let clean_name = clean_name.split('/').next().unwrap_or(clean_name);
    let clean_name = if let Some(rest) = clean_name.strip_prefix('[') {
        rest.split(']').next().unwrap_or(clean_name)
    } else {
        clean_name.split(':').next().unwrap_or(clean_name)
    };

    if clean_name.parse::<std::net::IpAddr>().is_ok() || clean_name.is_empty() {
        "localhost"
    } else {
        clean_name
    }
}

/// Extract clean host (domain, IPv4, or bracketless IPv6) and optional explicit port
/// from a relay server string such as `10.157.89.174:21117`, `[::1]:4433`, or `wss://desk.example.com/ws`.
pub fn extract_host_and_port_for_quic(relay_server: &str) -> (String, Option<u16>) {
    let trimmed = relay_server.trim();
    let no_scheme = trimmed
        .trim_start_matches("https://")
        .trim_start_matches("http://")
        .trim_start_matches("wss://")
        .trim_start_matches("ws://");
    let authority = no_scheme.split('/').next().unwrap_or(no_scheme).trim();
    if authority.is_empty() {
        return (String::new(), None);
    }
    if let Some(rest) = authority.strip_prefix('[') {
        if let Some((v6, after)) = rest.split_once(']') {
            let port = after.strip_prefix(':').and_then(|p| p.parse::<u16>().ok());
            return (v6.to_string(), port);
        }
    }
    if authority.parse::<std::net::IpAddr>().is_ok() {
        return (authority.to_string(), None);
    }
    if let Some((h, p)) = authority.rsplit_once(':') {
        if let Ok(port) = p.parse::<u16>() {
            return (h.to_string(), Some(port));
        }
    }
    (authority.to_string(), None)
}

/// Build ordered QUIC candidate ports for a relay server.
/// - If `QUIC_RELAY_PORTS` env var is set (e.g. `443,4433`), honor it.
/// - Otherwise if the server explicitly specifies a QUIC port (`443` or `4433`), try it first
///   and fall back to the other; if it carries standard TCP relay port `21117` or no port,
///   try `[4433, 443]`.
pub fn candidate_quic_ports(explicit_port: Option<u16>, env_ports: Option<&str>) -> Vec<u16> {
    let mut ports = Vec::new();
    if let Some(spec) = env_ports.map(str::trim).filter(|s| !s.is_empty()) {
        for part in spec.split(',') {
            if let Ok(p) = part.trim().parse::<u16>() {
                if p > 0 && !ports.contains(&p) {
                    ports.push(p);
                }
            }
        }
    }
    if !ports.is_empty() {
        return ports;
    }
    match explicit_port {
        Some(443) => vec![443, 4433],
        Some(4433) => vec![4433, 443],
        _ => vec![4433, 443],
    }
}

pub struct QuicFramedStream {
    endpoint: Endpoint,
    bind_addr: SocketAddr,
    conn: Connection,
    send: SendStream,
    recv: RecvStream,
    addr: SocketAddr,
    key: Option<crate::tcp::Encrypt>,
    raw: bool,
    send_timeout_ms: u64,
    read_buf: BytesMut,
    ctrl_scratch: Vec<u8>,
    max_packet_length: usize,
    last_rebind: Option<std::time::Instant>,
    is_quic_v2: bool,
    relay_meta: Option<(String, String)>,
    aux_spawned: bool,
    aux_ready_rx: Option<mpsc::UnboundedReceiver<(QuicLane, AuxQuicLane)>>,
    media_lane: Option<AuxQuicLane>,
    bulk_lane: Option<AuxQuicLane>,
}

impl QuicFramedStream {
    pub async fn connect(
        target: SocketAddr,
        server_name: &str,
        ms_timeout: u64,
    ) -> ResultType<Self> {
        let mut crypto = rustls::ClientConfig::builder()
            .with_safe_defaults()
            .with_custom_certificate_verifier(Arc::new(SkipServerVerification))
            .with_no_client_auth();
        // Prefer rustdesk-quic-v2 (multi-stream priority isolation) with automatic v1 fallback.
        crypto.alpn_protocols = vec![QUIC_ALPN_V2.to_vec(), QUIC_ALPN_V1.to_vec()];

        let mut client_config = ClientConfig::new(Arc::new(crypto));
        let mut transport = quinn::TransportConfig::default();
        // 5s keep-alive preserves NAT bindings without waking Wi-Fi radios every second;
        // 60s idle timeout gives enough headroom to migrate across Wi-Fi AP roams / NIC switches.
        transport.keep_alive_interval(Some(Duration::from_secs(5)));
        transport.congestion_controller_factory(Arc::new(
            quinn::congestion::BbrConfig::default(),
        ));
        transport.initial_mtu(1200);
        transport.min_mtu(1200);
        transport.mtu_discovery_config(None);
        if let Ok(idle) = IdleTimeout::try_from(Duration::from_secs(60)) {
            transport.max_idle_timeout(Some(idle));
        }
        client_config.transport_config(Arc::new(transport));

        let bind_addr: SocketAddr = if target.is_ipv6() {
            "[::]:0".parse().unwrap()
        } else {
            "0.0.0.0:0".parse().unwrap()
        };

        let mut endpoint = Endpoint::client(bind_addr)?;
        endpoint.set_default_client_config(client_config);

        let tls_sni = normalize_tls_sni(server_name);
        info!("🚀 [NATIVE-QUIC] Connecting Native QUIC Endpoint to {} (server_name: {}, tls_sni: {})", target, server_name, tls_sni);
        let connecting = endpoint.connect(target, tls_sni)?;
        
        let conn = tokio::time::timeout(
            Duration::from_millis(ms_timeout),
            connecting
        ).await.map_err(|_| anyhow::anyhow!("QUIC connection timeout"))??;

        let negotiated_alpn = conn
            .handshake_data()
            .and_then(|hs| {
                hs.downcast_ref::<quinn::crypto::rustls::HandshakeData>()
                    .and_then(|d| d.protocol.clone())
            })
            .unwrap_or_default();
        let is_quic_v2 = negotiated_alpn.as_slice() == QUIC_ALPN_V2;

        info!(
            "🎉 [NATIVE-QUIC] QUIC Connection established with {} (ALPN: {}, BBR + Migration enabled)!",
            target,
            String::from_utf8_lossy(&negotiated_alpn)
        );
        let (send, recv) = conn.open_bi().await?;
        let _ = send.set_priority(QuicLane::Control.priority());

        Ok(Self {
            endpoint,
            bind_addr,
            conn,
            send,
            recv,
            addr: target,
            key: None,
            raw: true,
            send_timeout_ms: 10000,
            read_buf: BytesMut::new(),
            ctrl_scratch: vec![0u8; 65536],
            max_packet_length: usize::MAX,
            last_rebind: None,
            is_quic_v2,
            relay_meta: None,
            aux_spawned: false,
            aux_ready_rx: None,
            media_lane: None,
            bulk_lane: None,
        })
    }

    /// Arm QUIC v2 auxiliary lanes (`#q2m` Media + `#q2b` Bulk) using the relay session's
    /// UUID and licence key. Lanes start automatically once E2E encryption is configured.
    pub fn configure_v2_relay(&mut self, uuid: String, licence_key: String) {
        if self.is_quic_v2 && !uuid.is_empty() {
            self.relay_meta = Some((uuid, licence_key));
            self.maybe_spawn_aux_lanes();
        }
    }

    #[inline]
    pub fn is_quic_v2(&self) -> bool {
        self.is_quic_v2
    }

    #[inline]
    pub fn has_active_lane(&self, lane: QuicLane) -> bool {
        match lane {
            QuicLane::Control => true,
            QuicLane::Media => self.media_lane.is_some(),
            QuicLane::Bulk => self.bulk_lane.is_some(),
        }
    }

    fn maybe_spawn_aux_lanes(&mut self) {
        if !self.is_quic_v2 || self.aux_spawned {
            return;
        }
        let (Some(base_enc), Some((uuid, licence_key))) = (self.key.as_ref(), self.relay_meta.as_ref()) else {
            return;
        };
        let (tx, rx) = mpsc::unbounded_channel();
        let mut spawned_any = false;
        for lane in [QuicLane::Media, QuicLane::Bulk] {
            let Ok(send_enc) = base_enc.derive_lane(lane.lane_id()) else {
                continue;
            };
            let Ok(recv_enc) = base_enc.derive_lane(lane.lane_id()) else {
                continue;
            };
            let conn = self.conn.clone();
            let uuid = uuid.clone();
            let key = licence_key.clone();
            let tx_lane = tx.clone();
            spawned_any = true;
            tokio::spawn(async move {
                if let Some(aux) = establish_aux_quic_lane(conn, lane, uuid, key, send_enc, recv_enc).await {
                    let _ = tx_lane.send((lane, aux));
                }
            });
        }
        if spawned_any {
            self.aux_spawned = true;
            self.aux_ready_rx = Some(rx);
        }
    }

    fn poll_aux_lanes_ready(&mut self) {
        let mut channel_closed = false;
        if let Some(rx) = self.aux_ready_rx.as_mut() {
            loop {
                match rx.try_recv() {
                    Ok((QuicLane::Media, aux)) => {
                        self.media_lane = Some(aux);
                    }
                    Ok((QuicLane::Bulk, aux)) => {
                        self.bulk_lane = Some(aux);
                    }
                    Ok((QuicLane::Control, _)) => {}
                    Err(mpsc::error::TryRecvError::Empty) => break,
                    Err(mpsc::error::TryRecvError::Disconnected) => {
                        channel_closed = true;
                        break;
                    }
                }
            }
        }
        if channel_closed {
            self.aux_ready_rx = None;
        }
    }

    /// Proactively rebind the underlying OS UDP socket on the Quinn endpoint so active QUIC
    /// connections seamlessly trigger `PATH_CHALLENGE` and migrate across Wi-Fi AP roams or
    /// wired/wireless NIC switches (especially on Windows where old sockets report WSAENETUNREACH).
    /// Rate-limited to at most once every 3 seconds.
    pub fn try_rebind_on_network_change(&mut self) -> ResultType<bool> {
        if let Some(prev) = self.last_rebind {
            if prev.elapsed() < Duration::from_secs(3) {
                return Ok(false);
            }
        }
        let fresh_socket = std::net::UdpSocket::bind(self.bind_addr)?;
        self.endpoint.rebind(fresh_socket)?;
        self.last_rebind = Some(std::time::Instant::now());
        info!(
            "🔄 [NATIVE-QUIC] Rebound local UDP socket ({}) for QUIC connection migration -> {}",
            self.bind_addr, self.addr
        );
        Ok(true)
    }

    /// Current smoothed RTT estimated by Quinn's QUIC transport layer.
    #[inline]
    pub fn rtt(&self) -> Duration {
        self.conn.rtt()
    }

    /// Returns cumulative `(lost_packets, sent_packets)` from Quinn path stats.
    pub fn packet_loss_counters(&self) -> (u64, u64) {
        let stats = self.conn.stats();
        (stats.path.lost_packets, stats.path.sent_packets)
    }

    #[inline]
    pub fn remote_addr(&self) -> SocketAddr {
        self.addr
    }

    pub fn set_send_timeout(&mut self, ms: u64) {
        self.send_timeout_ms = ms;
    }

    pub fn set_raw(&mut self) {
        self.raw = true;
    }

    pub fn set_max_packet_length(&mut self, n: usize) {
        self.max_packet_length = n;
    }

    pub fn set_key(&mut self, key: sodiumoxide::crypto::secretbox::Key) {
        info!("🔐 [NATIVE-QUIC] Symmetric encryption key registered successfully on QUIC stream! Switching to framed stream mode.");
        self.key = Some(crate::tcp::Encrypt::new(key));
        self.raw = false;
        self.maybe_spawn_aux_lanes();
    }

    pub fn set_key_split(
        &mut self,
        key: sodiumoxide::crypto::secretbox::Key,
        is_initiator: bool,
        t: &crate::tcp::KxTranscript,
    ) -> ResultType<()> {
        info!("🔐 [NATIVE-QUIC] Split encryption key (kx_v1) registered successfully on QUIC stream! Switching to framed stream mode.");
        self.key = Some(crate::tcp::Encrypt::new_split(key, is_initiator, t)?);
        self.raw = false;
        self.maybe_spawn_aux_lanes();
        Ok(())
    }

    pub fn is_secured(&self) -> bool {
        self.key.is_some()
    }

    pub fn local_addr(&self) -> SocketAddr {
        self.conn.local_ip().map(|ip| SocketAddr::new(ip, 0)).unwrap_or(self.addr)
    }

    #[inline(always)]
    pub async fn send_bytes(&mut self, bytes: Bytes) -> ResultType<()> {
        self.send_bytes_on_lane(bytes, QuicLane::Control).await
    }

    /// Send a packet on the requested QUIC v2 logical lane (`Control`, `Media`, or `Bulk`).
    /// Falls back transparently to Stream 0 (`Control`) when `v1` is negotiated, before E2E
    /// encryption is established, or when the peer has not paired the auxiliary sub-stream.
    #[inline(always)]
    pub async fn send_bytes_on_lane(&mut self, bytes: Bytes, lane: QuicLane) -> ResultType<()> {
        self.poll_aux_lanes_ready();

        if !self.raw && lane != QuicLane::Control {
            let aux_slot = match lane {
                QuicLane::Media => &mut self.media_lane,
                QuicLane::Bulk => &mut self.bulk_lane,
                QuicLane::Control => unreachable!(),
            };
            if let Some(aux) = aux_slot.as_mut() {
                let encrypted = Bytes::from(aux.send_enc.enc(&bytes));
                let mut codec = crate::bytes_codec::BytesCodec::new();
                let mut frame = BytesMut::new();
                if codec.encode(encrypted, &mut frame).is_ok() {
                    let write_res = tokio::time::timeout(
                        Duration::from_millis(self.send_timeout_ms),
                        aux.send.write_all(&frame),
                    )
                    .await;
                    match write_res {
                        Ok(Ok(())) => return Ok(()),
                        Ok(Err(e)) => {
                            log::warn!(
                                "⚠️ [NATIVE-QUIC-V2] {:?} lane send error ({:?}); falling back to primary stream",
                                lane,
                                e
                            );
                            *aux_slot = None;
                        }
                        Err(_) => {
                            let _ = self.try_rebind_on_network_change();
                            return Err(anyhow::anyhow!("QUIC {:?} lane send timeout", lane));
                        }
                    }
                }
            }
        }

        let is_encrypted = self.key.is_some();
        let bytes_to_send = if let Some(encrypt) = self.key.as_mut() {
            Bytes::from(encrypt.enc(&bytes))
        } else {
            bytes
        };

        if self.raw {
            log::debug!("📤 [NATIVE-QUIC-SEND] Sending raw un-framed packet: len={} B", bytes_to_send.len());
            tokio::time::timeout(
                Duration::from_millis(self.send_timeout_ms),
                self.send.write_all(&bytes_to_send)
            ).await.map_err(|_| anyhow::anyhow!("QUIC send timeout"))??;
        } else {
            let mut codec = crate::bytes_codec::BytesCodec::new();
            let mut frame = BytesMut::new();
            if let Err(e) = codec.encode(bytes_to_send.clone(), &mut frame) {
                return Err(anyhow::anyhow!("QUIC BytesCodec encode error: {:?}", e));
            }
            
            log::debug!(
                "📤 [NATIVE-QUIC-SEND] Sent framed packet: payload_len={} B, total_frame_len={} B, encrypted={}",
                bytes_to_send.len(),
                frame.len(),
                is_encrypted
            );

            tokio::time::timeout(
                Duration::from_millis(self.send_timeout_ms),
                self.send.write_all(&frame)
            ).await.map_err(|_| {
                let _ = self.try_rebind_on_network_change();
                anyhow::anyhow!("QUIC send timeout")
            })??;
        }
        Ok(())
    }

    #[inline(always)]
    pub async fn send_raw(&mut self, bytes: Vec<u8>) -> ResultType<()> {
        log::debug!("📤 [NATIVE-QUIC-SEND] Sending raw bytes: len={} B", bytes.len());
        tokio::time::timeout(
            Duration::from_millis(self.send_timeout_ms),
            self.send.write_all(&bytes)
        ).await.map_err(|_| anyhow::anyhow!("QUIC send raw timeout"))??;
        
        Ok(())
    }

    pub async fn next(&mut self) -> Option<Result<BytesMut, std::io::Error>> {
        if self.raw {
            if !self.read_buf.is_empty() {
                let mut data = self.read_buf.split_to(self.read_buf.len());
                if let Some(encrypt) = self.key.as_mut() {
                    if let Err(e) = encrypt.dec(&mut data) {
                        log::error!("❌ [NATIVE-QUIC-RECV] QUIC raw decryption failed on {} B! Error: {:?}", data.len(), e);
                        return Some(Err(e));
                    }
                }
                return Some(Ok(data));
            }
            let mut buf = vec![0u8; 65536];
            match self.recv.read(&mut buf).await {
                Ok(Some(n)) => {
                    let mut data = BytesMut::from(&buf[..n]);
                    if let Some(encrypt) = self.key.as_mut() {
                        if let Err(e) = encrypt.dec(&mut data) {
                            log::error!("❌ [NATIVE-QUIC-RECV] QUIC raw decryption failed on {} B! Error: {:?}", n, e);
                            return Some(Err(e));
                        }
                        log::debug!("✅ [NATIVE-QUIC-RECV] QUIC raw payload decrypted: len={} B", data.len());
                    } else {
                        log::debug!("🔍 [NATIVE-QUIC-RECV] Read {} raw unencrypted bytes from QUIC endpoint", data.len());
                    }
                    Some(Ok(data))
                }
                Ok(None) => {
                    log::info!("🔌 [NATIVE-QUIC-RECV] QUIC stream returned EOF");
                    None
                }
                Err(e) => {
                    log::warn!("⚠️ [NATIVE-QUIC-RECV] QUIC stream raw read error: {:?}", e);
                    Some(Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, e)))
                }
            }
        } else {
            enum ReadEvent {
                Ctrl(Result<Option<usize>, quinn::ReadError>),
                Media(Result<Option<usize>, quinn::ReadError>),
                Bulk(Result<Option<usize>, quinn::ReadError>),
                AuxReady(Option<(QuicLane, AuxQuicLane)>),
            }

            loop {
                self.poll_aux_lanes_ready();

                // Always prioritize Control frames before Media and Bulk.
                if let Some(res) = try_decode_framed_packet(
                    &mut self.read_buf,
                    self.key.as_mut(),
                    self.max_packet_length,
                    true,
                ) {
                    return Some(res);
                }

                if let Some(media) = self.media_lane.as_mut() {
                    if let Some(res) = try_decode_framed_packet(
                        &mut media.read_buf,
                        Some(&mut media.recv_enc),
                        self.max_packet_length,
                        false,
                    ) {
                        match res {
                            Ok(data) => return Some(Ok(data)),
                            Err(e) => {
                                log::warn!(
                                    "⚠️ [NATIVE-QUIC-V2] Media lane decode error ({:?}); falling back to primary stream",
                                    e
                                );
                                self.media_lane = None;
                            }
                        }
                    }
                }

                if let Some(bulk) = self.bulk_lane.as_mut() {
                    if let Some(res) = try_decode_framed_packet(
                        &mut bulk.read_buf,
                        Some(&mut bulk.recv_enc),
                        self.max_packet_length,
                        false,
                    ) {
                        match res {
                            Ok(data) => return Some(Ok(data)),
                            Err(e) => {
                                log::warn!(
                                    "⚠️ [NATIVE-QUIC-V2] Bulk lane decode error ({:?}); falling back to primary stream",
                                    e
                                );
                                self.bulk_lane = None;
                            }
                        }
                    }
                }

                let event = {
                    let ctrl_recv = &mut self.recv;
                    let ctrl_scratch = &mut self.ctrl_scratch;
                    let media_parts = self
                        .media_lane
                        .as_mut()
                        .map(|l| (&mut l.recv, &mut l.scratch));
                    let bulk_parts = self
                        .bulk_lane
                        .as_mut()
                        .map(|l| (&mut l.recv, &mut l.scratch));
                    let aux_rx = self.aux_ready_rx.as_mut();

                    tokio::select! {
                        biased;
                        res = ctrl_recv.read(ctrl_scratch) => ReadEvent::Ctrl(res),
                        res = async {
                            match media_parts {
                                Some((r, buf)) => r.read(buf).await,
                                None => std::future::pending().await,
                            }
                        } => ReadEvent::Media(res),
                        res = async {
                            match bulk_parts {
                                Some((r, buf)) => r.read(buf).await,
                                None => std::future::pending().await,
                            }
                        } => ReadEvent::Bulk(res),
                        ready = async {
                            match aux_rx {
                                Some(rx) => rx.recv().await,
                                None => std::future::pending().await,
                            }
                        } => ReadEvent::AuxReady(ready),
                    }
                };

                match event {
                    ReadEvent::Ctrl(Ok(Some(n))) => {
                        self.read_buf.extend_from_slice(&self.ctrl_scratch[..n]);
                    }
                    ReadEvent::Ctrl(Ok(None)) => {
                        if self.read_buf.is_empty() {
                            log::info!("🔌 [NATIVE-QUIC-RECV] QUIC stream closed by peer (EOF)");
                            return None;
                        } else {
                            log::warn!(
                                "⚠️ [NATIVE-QUIC-RECV] QUIC stream closed with incomplete frame ({} B remaining in buffer)",
                                self.read_buf.len()
                            );
                            return Some(Err(std::io::Error::new(
                                std::io::ErrorKind::UnexpectedEof,
                                "incomplete frame on EOF",
                            )));
                        }
                    }
                    ReadEvent::Ctrl(Err(e)) => {
                        log::warn!("⚠️ [NATIVE-QUIC-RECV] QUIC stream read error: {:?}", e);
                        return Some(Err(std::io::Error::new(
                            std::io::ErrorKind::UnexpectedEof,
                            e,
                        )));
                    }
                    ReadEvent::Media(Ok(Some(n))) => {
                        if let Some(media) = self.media_lane.as_mut() {
                            media.read_buf.extend_from_slice(&media.scratch[..n]);
                        }
                    }
                    ReadEvent::Media(Ok(None) | Err(_)) => {
                        log::debug!("ℹ️ [NATIVE-QUIC-V2] Media lane closed; continuing on primary stream");
                        self.media_lane = None;
                    }
                    ReadEvent::Bulk(Ok(Some(n))) => {
                        if let Some(bulk) = self.bulk_lane.as_mut() {
                            bulk.read_buf.extend_from_slice(&bulk.scratch[..n]);
                        }
                    }
                    ReadEvent::Bulk(Ok(None) | Err(_)) => {
                        log::debug!("ℹ️ [NATIVE-QUIC-V2] Bulk lane closed; continuing on primary stream");
                        self.bulk_lane = None;
                    }
                    ReadEvent::AuxReady(Some((QuicLane::Media, aux))) => {
                        self.media_lane = Some(aux);
                    }
                    ReadEvent::AuxReady(Some((QuicLane::Bulk, aux))) => {
                        self.bulk_lane = Some(aux);
                    }
                    ReadEvent::AuxReady(Some((QuicLane::Control, _))) => {}
                    ReadEvent::AuxReady(None) => {
                        self.aux_ready_rx = None;
                    }
                }
            }
        }
    }

    pub async fn next_timeout(&mut self, timeout_ms: u64) -> Option<Result<BytesMut, std::io::Error>> {
        match tokio::time::timeout(Duration::from_millis(timeout_ms), self.next()).await {
            Ok(res) => res,
            Err(_) => {
                // On sustained silence / roam stall (> 3s), proactively rebind local UDP socket
                // so Quinn probes the new interface path without dropping the session.
                if timeout_ms >= 3000 {
                    let _ = self.try_rebind_on_network_change();
                }
                None
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_extract_host_and_port_and_sni() {
        assert_eq!(
            extract_host_and_port_for_quic("10.157.89.174:21117"),
            ("10.157.89.174".to_string(), Some(21117))
        );
        assert_eq!(
            extract_host_and_port_for_quic("desk.example.com:443"),
            ("desk.example.com".to_string(), Some(443))
        );
        assert_eq!(
            extract_host_and_port_for_quic("wss://desk.example.com/ws/relay"),
            ("desk.example.com".to_string(), None)
        );
        assert_eq!(
            extract_host_and_port_for_quic("[2001:db8::1]:4433"),
            ("2001:db8::1".to_string(), Some(4433))
        );
        assert_eq!(normalize_tls_sni("10.157.89.174:4433"), "localhost");
        assert_eq!(normalize_tls_sni("wss://desk.example.com:443/ws"), "desk.example.com");
    }

    #[test]
    fn test_candidate_quic_ports() {
        assert_eq!(candidate_quic_ports(None, None), vec![4433, 443]);
        assert_eq!(candidate_quic_ports(Some(21117), None), vec![4433, 443]);
        assert_eq!(candidate_quic_ports(Some(443), None), vec![443, 4433]);
        assert_eq!(candidate_quic_ports(Some(4433), None), vec![4433, 443]);
        assert_eq!(
            candidate_quic_ports(Some(21117), Some("443, 4433, 8443")),
            vec![443, 4433, 8443]
        );
    }

    fn make_test_quic_server(alpns: Vec<Vec<u8>>) -> (Endpoint, SocketAddr, std::path::PathBuf) {
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("hbb_quic_test_{}_{}", std::process::id(), ts));
        std::fs::create_dir_all(&dir).unwrap();
        let cert_der = dir.join("cert.der");
        let key_der = dir.join("key.der");
        let cert_pem = dir.join("cert.pem");
        let key_pem = dir.join("key.pem");
        let status = std::process::Command::new("openssl")
            .args([
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-keyout",
                key_pem.to_str().unwrap(),
                "-out",
                cert_pem.to_str().unwrap(),
                "-days",
                "1",
                "-nodes",
                "-subj",
                "/CN=localhost",
            ])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .expect("openssl required for QUIC loopback test");
        assert!(status.success());
        assert!(std::process::Command::new("openssl")
            .args(["x509", "-in", cert_pem.to_str().unwrap(), "-outform", "DER", "-out", cert_der.to_str().unwrap()])
            .status()
            .unwrap()
            .success());
        assert!(std::process::Command::new("openssl")
            .args(["pkcs8", "-topk8", "-nocrypt", "-in", key_pem.to_str().unwrap(), "-outform", "DER", "-out", key_der.to_str().unwrap()])
            .status()
            .unwrap()
            .success());

        let cert = Certificate(std::fs::read(&cert_der).unwrap());
        let key = rustls::PrivateKey(std::fs::read(&key_der).unwrap());
        let mut tls = rustls::ServerConfig::builder()
            .with_safe_defaults()
            .with_no_client_auth()
            .with_single_cert(vec![cert], key)
            .unwrap();
        tls.alpn_protocols = alpns;
        let server_cfg = quinn::ServerConfig::with_crypto(Arc::new(tls));
        let udp = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        let addr = udp.local_addr().unwrap();
        let ep = Endpoint::new(
            quinn::EndpointConfig::default(),
            Some(server_cfg),
            udp,
            Arc::new(quinn::TokioRuntime),
        )
        .unwrap();
        (ep, addr, dir)
    }

    async fn run_mock_hbbr(ep: Endpoint) {
        use std::collections::HashMap;
        let peers: Arc<tokio::sync::Mutex<HashMap<String, (SendStream, RecvStream)>>> =
            Arc::new(tokio::sync::Mutex::new(HashMap::new()));
        while let Some(connecting) = ep.accept().await {
            let peers = peers.clone();
            tokio::spawn(async move {
                let Ok(conn) = connecting.await else { return };
                while let Ok((mut send, mut recv)) = conn.accept_bi().await {
                    let peers = peers.clone();
                    tokio::spawn(async move {
                        let mut buf = [0u8; 4096];
                        let Ok(Ok(Some(n))) =
                            tokio::time::timeout(Duration::from_secs(3), recv.read(&mut buf)).await
                        else {
                            return;
                        };
                        let Ok(msg) =
                            crate::rendezvous_proto::RendezvousMessage::parse_from_bytes(&buf[..n])
                        else {
                            return;
                        };
                        let Some(crate::rendezvous_proto::rendezvous_message::Union::RequestRelay(rf)) =
                            msg.union
                        else {
                            return;
                        };
                        let is_aux = rf.uuid.ends_with(QUIC_V2_MEDIA_SUFFIX)
                            || rf.uuid.ends_with(QUIC_V2_BULK_SUFFIX);
                        let paired = peers.lock().await.remove(&rf.uuid);
                        if let Some((mut p_send, mut p_recv)) = paired {
                            if is_aux {
                                let _ = send.write_all(QUIC_V2_PAIR_ACK).await;
                                let _ = p_send.write_all(QUIC_V2_PAIR_ACK).await;
                            }
                            let a_to_b = tokio::spawn(async move {
                                let _ = tokio::io::copy(&mut recv, &mut p_send).await;
                            });
                            let b_to_a = tokio::spawn(async move {
                                let _ = tokio::io::copy(&mut p_recv, &mut send).await;
                            });
                            let _ = tokio::join!(a_to_b, b_to_a);
                        } else {
                            peers.lock().await.insert(rf.uuid, (send, recv));
                        }
                    });
                }
            });
        }
    }

    #[tokio::test]
    async fn test_quic_v2_multistream_end_to_end_and_v1_fallback() {
        // 1. QUIC v2 server + two QUIC v2 peers activate Control + Media + Bulk lanes.
        let (ep_v2, addr_v2, dir_v2) =
            make_test_quic_server(vec![QUIC_ALPN_V2.to_vec(), QUIC_ALPN_V1.to_vec()]);
        let srv_v2 = tokio::spawn(run_mock_hbbr(ep_v2));

        let mut a = QuicFramedStream::connect(addr_v2, "localhost", 3000).await.unwrap();
        let mut b = QuicFramedStream::connect(addr_v2, "localhost", 3000).await.unwrap();
        assert!(a.is_quic_v2());
        assert!(b.is_quic_v2());

        let mut req = crate::rendezvous_proto::RendezvousMessage::new();
        req.set_request_relay(crate::rendezvous_proto::RequestRelay {
            uuid: "u-v2".to_string(),
            licence_key: "k".to_string(),
            ..Default::default()
        });
        let req_bytes = Bytes::from(req.write_to_bytes().unwrap());
        a.send_bytes(req_bytes.clone()).await.unwrap();
        b.send_bytes(req_bytes).await.unwrap();
        a.configure_v2_relay("u-v2".to_string(), "k".to_string());
        b.configure_v2_relay("u-v2".to_string(), "k".to_string());

        let key = sodiumoxide::crypto::secretbox::gen_key();
        a.set_key(key.clone());
        b.set_key(key);

        // Poll until both Media & Bulk lanes become active on both sides
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while !(a.has_active_lane(QuicLane::Media)
            && a.has_active_lane(QuicLane::Bulk)
            && b.has_active_lane(QuicLane::Media)
            && b.has_active_lane(QuicLane::Bulk))
        {
            assert!(
                tokio::time::Instant::now() < deadline,
                "timed out waiting for QUIC v2 auxiliary lanes"
            );
            a.poll_aux_lanes_ready();
            b.poll_aux_lanes_ready();
            tokio::time::sleep(Duration::from_millis(15)).await;
        }

        // Send messages on all 3 lanes and verify all arrive decrypted intact.
        a.send_bytes_on_lane(Bytes::from_static(b"ctrl-msg"), QuicLane::Control)
            .await
            .unwrap();
        a.send_bytes_on_lane(Bytes::from_static(b"media-msg"), QuicLane::Media)
            .await
            .unwrap();
        a.send_bytes_on_lane(Bytes::from_static(b"bulk-msg"), QuicLane::Bulk)
            .await
            .unwrap();

        let mut received = Vec::new();
        for _ in 0..3 {
            let pkt = tokio::time::timeout(Duration::from_secs(2), b.next())
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            received.push(pkt.to_vec());
        }
        assert!(received.contains(&b"ctrl-msg".to_vec()));
        assert!(received.contains(&b"media-msg".to_vec()));
        assert!(received.contains(&b"bulk-msg".to_vec()));

        srv_v2.abort();
        let _ = std::fs::remove_dir_all(dir_v2);

        // 2. QUIC v1-only server negotiates rustdesk-quic-v1 and never opens aux lanes.
        let (ep_v1, addr_v1, dir_v1) = make_test_quic_server(vec![QUIC_ALPN_V1.to_vec()]);
        let srv_v1 = tokio::spawn(run_mock_hbbr(ep_v1));

        let mut c = QuicFramedStream::connect(addr_v1, "localhost", 3000).await.unwrap();
        let mut d = QuicFramedStream::connect(addr_v1, "localhost", 3000).await.unwrap();
        assert!(!c.is_quic_v2());
        assert!(!d.is_quic_v2());

        let mut req1 = crate::rendezvous_proto::RendezvousMessage::new();
        req1.set_request_relay(crate::rendezvous_proto::RequestRelay {
            uuid: "u-v1".to_string(),
            licence_key: "k".to_string(),
            ..Default::default()
        });
        let req1_bytes = Bytes::from(req1.write_to_bytes().unwrap());
        c.send_bytes(req1_bytes.clone()).await.unwrap();
        d.send_bytes(req1_bytes).await.unwrap();
        c.configure_v2_relay("u-v1".to_string(), "k".to_string());
        d.configure_v2_relay("u-v1".to_string(), "k".to_string());

        let key1 = sodiumoxide::crypto::secretbox::gen_key();
        c.set_key(key1.clone());
        d.set_key(key1);
        tokio::time::sleep(Duration::from_millis(80)).await;
        assert!(!c.has_active_lane(QuicLane::Media));
        assert!(!c.has_active_lane(QuicLane::Bulk));

        c.send_bytes_on_lane(Bytes::from_static(b"v1-media-fallback"), QuicLane::Media)
            .await
            .unwrap();
        let got = tokio::time::timeout(Duration::from_secs(2), d.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(got.as_ref(), b"v1-media-fallback");

        srv_v1.abort();
        let _ = std::fs::remove_dir_all(dir_v1);
    }
}
