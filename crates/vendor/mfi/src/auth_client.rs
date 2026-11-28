//! MFi signer abstraction — the [`MfiSigner`] trait the MFi-SAP server calls to fetch the accessory
//! certificate and sign challenge digests. The production impl is carplayd's `LocalMfiSigner` over the
//! local i2c MFi chip; tests use a mock. (audit Fix #19 removed the dead `MfiAuthClient` TCP client to
//! the ncm_carplayd auth service — all production MFi is the local coprocessor.)

use std::io;

/// Supplies the accessory certificate and its corresponding RSA or ECDSA signatures.
pub trait MfiSigner {
    /// The accessory's MFi certificate (DER), used by the phone to verify the signature.
    fn copy_certificate(&mut self) -> io::Result<Vec<u8>>;
    /// Sign the protocol's prehashed digest (SHA-1 for 2.x, SHA-256 for 3.x).
    fn create_signature(&mut self, digest: &[u8]) -> io::Result<Vec<u8>>;
}
