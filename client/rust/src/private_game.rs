// SPDX-License-Identifier: MPL-2.0
//! Private TLS admission. Trust roots and participant keys are configured
//! independently of the invitation. A successful claim is ephemeral.
use crate::{Error, PhoenixClient, TextTransport, WebSocketTransport};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject};
use serde::Deserialize;
use serde_json::{Value, json};
use std::sync::Arc;
use tokio_tungstenite::{Connector, connect_async_tls_with_config};
use url::Url;

const PROTOCOL: &str = "admission-v1";

/// The operator issues one file per role. Deliberately has no Debug output.
#[derive(Deserialize)]
pub struct Invite {
    pub endpoint: String,
    pub session_id: String,
    pub game: String,
    pub role: String,
    pub epoch: String,
    pub participant_id: String,
    pub protocol: String,
    #[serde(default)]
    pub roster_revision: Option<u64>,
    #[serde(default)]
    pub capacity: Option<u64>,
    #[serde(default)]
    pub binary_format: Option<String>,
    #[serde(default)]
    pub tier: Option<String>,
    pub(crate) ticket: String,
}

/// A live seat's rotating credential. The sequence belongs to the relay,
/// independently of the consumer's simulation or checkpoint counters.
pub struct Claim {
    pub rejoin_token: String,
    pub last_seq: Option<u64>,
}

fn invalid(message: &str) -> Error {
    Error::Protocol(message.to_owned())
}

impl Invite {
    /// Use a trusted endpoint supplied by the operator independently of the
    /// invitation. No redirects, cookies, system roots or credential-bearing URLs.
    pub async fn connect(
        &self,
        expected_endpoint: &str,
        ca: &[u8],
        certificate: &[u8],
        key: &[u8],
    ) -> Result<WebSocketTransport, Error> {
        let mut url = Url::parse(expected_endpoint)?;
        let path = match self.protocol.as_str() {
            PROTOCOL => "/voice/websocket",
            crate::session::PROTOCOL => "/session/websocket",
            _ => return Err(invalid("unsupported private session protocol")),
        };
        if url != Url::parse(&self.endpoint)?
            || url.scheme() != "wss"
            || url.host().is_none()
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
            || url.path() != path
        {
            return Err(invalid(
                "expected the configured private WSS game endpoint and negotiated protocol",
            ));
        }
        let mut roots = rustls::RootCertStore::empty();
        for der in CertificateDer::pem_slice_iter(ca) {
            roots
                .add(der.map_err(|_| invalid("invalid host CA PEM"))?)
                .map_err(|_| invalid("invalid host trust root"))?;
        }
        if roots.is_empty() {
            return Err(invalid("empty host trust store"));
        }
        let certs = CertificateDer::pem_slice_iter(certificate)
            .collect::<Result<Vec<_>, _>>()
            .map_err(|_| invalid("invalid participant certificate"))?;
        let key =
            PrivateKeyDer::from_pem_slice(key).map_err(|_| invalid("invalid participant key"))?;
        let tls = rustls::ClientConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .map_err(|_| invalid("TLS versions unavailable"))?
        .with_root_certificates(roots)
        .with_client_auth_cert(certs, key)
        .map_err(|_| invalid("invalid participant identity"))?;
        url.set_query(Some("vsn=2.0.0"));
        let (socket, _) = connect_async_tls_with_config(
            url.as_str(),
            None,
            false,
            Some(Connector::Rustls(Arc::new(tls))),
        )
        .await?;
        Ok(WebSocketTransport { socket })
    }

    pub async fn claim<T: TextTransport>(
        &self,
        client: &mut PhoenixClient<T>,
        rejoin: Option<&str>,
    ) -> Result<Claim, Error> {
        if self.protocol != PROTOCOL {
            return Err(invalid("unsupported invitation protocol"));
        }
        let mut params = json!({"protocol":PROTOCOL, "encoding":"json", "binary_format":"none",
            "game":self.game, "role":self.role, "epoch":self.epoch});
        match rejoin {
            Some(token) => params["rejoin_token"] = json!(token),
            None => params["ticket"] = json!(self.ticket),
        }
        let r = client
            .join(&format!("game:{}", self.session_id), params)
            .await
            .map_err(|_| invalid("private seat claim refused or interrupted"))?;
        if r["protocol"] != PROTOCOL
            || r["session_id"] != self.session_id
            || r["game"] != self.game
            || r["role"] != self.role
            || r["epoch"] != self.epoch
            || r["participant_id"] != self.participant_id
            || r["evidence"] != "accepted"
            || r["issuer"] != "burble-admission"
        {
            return Err(invalid("seat receipt does not match the invitation"));
        }
        let token = r["rejoin_token"]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or_else(|| invalid("missing rejoin credential"))?;
        let seq = match r.get("last_seq") {
            Some(Value::Null) => None,
            Some(value) => Some(
                value
                    .as_u64()
                    .ok_or_else(|| invalid("invalid sequence high-water mark"))?,
            ),
            None => return Err(invalid("missing sequence high-water mark")),
        };
        Ok(Claim {
            rejoin_token: token.to_owned(),
            last_seq: seq,
        })
    }
}
