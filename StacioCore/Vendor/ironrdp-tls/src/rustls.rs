use std::io;
use std::sync::Arc;

use sha2::{Digest as _, Sha256};
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt as _};
use tokio_rustls::rustls;
use tokio_rustls::rustls::client::danger::{
    HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier,
};
use tokio_rustls::rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use tokio_rustls::rustls::{CertificateError, DigitallySignedStruct, Error, SignatureScheme};
use x509_cert::der::Decode as _;

pub type TlsStream<S> = tokio_rustls::client::TlsStream<S>;

/// Only the first three cases carry an identity the user can review. Never
/// derive a trust decision from remote strings or a formatted error report.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TlsFailure {
    UnknownIssuer([u8; 32]),
    NameMismatch([u8; 32]),
    Changed([u8; 32]),
    Expired,
    NotYetValid,
    InvalidCertificate,
    Handshake,
}

impl std::fmt::Display for TlsFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::UnknownIssuer(_) => "unknown certificate issuer",
            Self::NameMismatch(_) => "certificate name mismatch",
            Self::Changed(_) => "server certificate changed",
            Self::Expired => "certificate expired",
            Self::NotYetValid => "certificate not yet valid",
            Self::InvalidCertificate => "invalid server certificate",
            Self::Handshake => "TLS handshake failed",
        })
    }
}

impl std::error::Error for TlsFailure {}

impl TlsFailure {
    pub fn from_io(error: &io::Error) -> Self {
        match error.get_ref().and_then(|e| e.downcast_ref::<Error>()) {
            Some(Error::Other(other)) => other
                .0
                .downcast_ref::<Self>()
                .copied()
                .unwrap_or(Self::Handshake),
            Some(Error::InvalidCertificate(
                CertificateError::Expired | CertificateError::ExpiredContext { .. },
            )) => Self::Expired,
            Some(Error::InvalidCertificate(
                CertificateError::NotValidYet | CertificateError::NotValidYetContext { .. },
            )) => Self::NotYetValid,
            Some(Error::InvalidCertificate(_)) => Self::InvalidCertificate,
            _ => Self::Handshake,
        }
    }

    fn into_tls_error(self) -> Error {
        Error::Other(rustls::OtherError(Arc::new(self)))
    }
}

pub async fn upgrade<S>(
    stream: S,
    server_name: &str,
    ignore_certificate: bool,
) -> io::Result<(TlsStream<S>, x509_cert::Certificate)>
where
    S: Unpin + AsyncRead + AsyncWrite,
{
    upgrade_with_pin(stream, server_name, ignore_certificate, None).await
}

pub async fn upgrade_with_pin<S>(
    stream: S,
    server_name: &str,
    ignore_certificate: bool,
    pin: Option<[u8; 32]>,
) -> io::Result<(TlsStream<S>, x509_cert::Certificate)>
where
    S: Unpin + AsyncRead + AsyncWrite,
{
    let mut tls_stream = {
        let verifier = certificate_verifier(ignore_certificate, pin)?;
        let mut config = rustls::client::ClientConfig::builder()
            .dangerous()
            .with_custom_certificate_verifier(verifier)
            .with_no_client_auth();

        // This adds support for the SSLKEYLOGFILE env variable (https://wiki.wireshark.org/TLS#using-the-pre-master-secret)
        config.key_log = Arc::new(rustls::KeyLogFile::new());

        // Disable TLS resumption because it’s not supported by some services such as CredSSP.
        //
        // > The CredSSP Protocol does not extend the TLS wire protocol. TLS session resumption is not supported.
        //
        // source: https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-cssp/385a7489-d46b-464c-b224-f7340e308a5c
        config.resumption = rustls::client::Resumption::disabled();

        let config = Arc::new(config);

        let domain = ServerName::try_from(server_name.to_owned()).map_err(io::Error::other)?;

        tokio_rustls::TlsConnector::from(config)
            .connect(domain, stream)
            .await?
    };

    tls_stream.flush().await?;

    let tls_cert = {
        let cert = tls_stream
            .get_ref()
            .1
            .peer_certificates()
            .and_then(|certificates| certificates.first())
            .ok_or_else(|| io::Error::other("peer certificate is missing"))?;

        x509_cert::Certificate::from_der(cert).map_err(io::Error::other)?
    };

    Ok((tls_stream, tls_cert))
}

fn certificate_verifier(
    ignore_certificate: bool,
    pin: Option<[u8; 32]>,
) -> io::Result<Arc<dyn ServerCertVerifier>> {
    if ignore_certificate && pin.is_some() {
        return Err(io::Error::other("cannot ignore a pinned certificate"));
    }

    let native = rustls_native_certs::load_native_certs();
    let mut roots = rustls::RootCertStore::empty();
    let (accepted, _) = roots.add_parsable_certificates(native.certs);
    if accepted == 0 {
        return Err(io::Error::other(format!(
            "native certificate store contains no usable roots ({} load errors)",
            native.errors.len()
        )));
    }

    let verifier = rustls::client::WebPkiServerVerifier::builder(Arc::new(roots))
        .build()
        .map_err(io::Error::other)?;
    Ok(Arc::new(DesktopVerifier {
        strict: verifier,
        pin,
        ignore_certificate,
    }))
}

/// Report the TLS version and cipher suite negotiated for `stream`.
pub fn negotiated<S>(stream: &TlsStream<S>) -> crate::NegotiatedTls {
    let (_, connection) = stream.get_ref();
    crate::NegotiatedTls {
        version: connection
            .protocol_version()
            .map(|version| format!("{version:?}")),
        cipher_suite: connection
            .negotiated_cipher_suite()
            .map(|suite| format!("{:?}", suite.suite())),
    }
}

#[derive(Debug)]
struct DesktopVerifier {
    strict: Arc<dyn ServerCertVerifier>,
    pin: Option<[u8; 32]>,
    ignore_certificate: bool,
}

impl ServerCertVerifier for DesktopVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        server_name: &ServerName<'_>,
        ocsp: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, Error> {
        if self.ignore_certificate {
            return Ok(ServerCertVerified::assertion());
        }
        let strict =
            self.strict
                .verify_server_cert(end_entity, intermediates, server_name, ocsp, now);
        let digest: [u8; 32] = Sha256::digest(end_entity.as_ref()).into();
        let issue = match strict {
            Ok(ok) if self.pin.is_none() => return Ok(ok),
            Ok(_) => None,
            Err(Error::InvalidCertificate(CertificateError::UnknownIssuer)) => {
                Some(TlsFailure::UnknownIssuer(digest))
            }
            Err(Error::InvalidCertificate(
                CertificateError::NotValidForName | CertificateError::NotValidForNameContext { .. },
            )) => Some(TlsFailure::NameMismatch(digest)),
            Err(e) => return Err(e),
        };
        // An unknown issuer may mask a validity error. Never offer to pin a
        // malformed or out-of-date leaf, even if its hash was approved earlier.
        let cert = x509_cert::Certificate::from_der(end_entity)
            .map_err(|_| Error::InvalidCertificate(CertificateError::BadEncoding))?;
        let validity = cert.tbs_certificate.validity;
        if now.as_secs() < validity.not_before.to_unix_duration().as_secs() {
            return Err(Error::InvalidCertificate(CertificateError::NotValidYet));
        }
        if now.as_secs() > validity.not_after.to_unix_duration().as_secs() {
            return Err(Error::InvalidCertificate(CertificateError::Expired));
        }
        match (self.pin, issue) {
            (Some(pin), _) if pin != digest => Err(TlsFailure::Changed(digest).into_tls_error()),
            (None, Some(problem)) => Err(problem.into_tls_error()),
            _ => Ok(ServerCertVerified::assertion()),
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        self.strict.verify_tls12_signature(message, cert, dss)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        self.strict.verify_tls13_signature(message, cert, dss)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.strict.supported_verify_schemes()
    }
}

#[cfg(test)]
mod tests {
    use super::certificate_verifier;
    use tokio_rustls::rustls::pki_types::{CertificateDer, ServerName, UnixTime};

    #[test]
    fn ignored_certificate_policy_accepts_an_untrusted_certificate() {
        let verifier = certificate_verifier(true, None).expect("ignore verifier");

        let result = verifier.verify_server_cert(
            &CertificateDer::from(vec![0_u8]),
            &[],
            &ServerName::try_from("rdp.example.test").expect("server name"),
            &[],
            UnixTime::now(),
        );

        assert!(result.is_ok());
    }

    #[test]
    fn strict_certificate_policy_rejects_a_malformed_certificate() {
        let verifier = certificate_verifier(false, None).expect("strict verifier");

        let result = verifier.verify_server_cert(
            &CertificateDer::from(vec![0_u8]),
            &[],
            &ServerName::try_from("rdp.example.test").expect("server name"),
            &[],
            UnixTime::now(),
        );

        assert!(result.is_err());
    }
}
