//! Keys sealed with a key the app holds (Android): `<name>.sealed` files in the state
//! folder, encrypted with XChaCha20-Poly1305. The app keeps the 32-byte file key wrapped
//! by an Android Keystore key, so a copy of the folder alone doesn't open them.

use std::path::{Path, PathBuf};

use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use localdrop_core::{Error, Result};
use rand::RngCore;

use crate::settings::{SecretStore, write_atomic};

const NONCE: usize = 24;

/// A [`SecretStore`] of sealed files. The file name goes into the AEAD's associated
/// data, so one sealed key can't be swapped for another.
pub(crate) struct SealedFiles {
    root: PathBuf,
    cipher: XChaCha20Poly1305,
}

impl SealedFiles {
    pub(crate) fn new(root: &Path, key: &[u8; 32]) -> Self {
        Self {
            root: root.to_owned(),
            cipher: XChaCha20Poly1305::new(key.into()),
        }
    }

    fn file(&self, name: &str) -> PathBuf {
        self.root.join(format!("{name}.sealed"))
    }
}

fn err(what: &str) -> Error {
    Error::Protocol(format!("sealed key: {what}"))
}

impl SecretStore for SealedFiles {
    fn get(&self, name: &str) -> Result<Option<Vec<u8>>> {
        let bytes = match std::fs::read(self.file(name)) {
            Ok(b) => b,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e.into()),
        };
        if bytes.len() < NONCE {
            return Err(err("too short"));
        }
        let (nonce, sealed) = bytes.split_at(NONCE);
        self.cipher
            .decrypt(
                XNonce::from_slice(nonce),
                Payload {
                    msg: sealed,
                    aad: name.as_bytes(),
                },
            )
            .map(Some)
            .map_err(|_| err("can't open (wrong key or damaged)"))
    }

    fn set(&self, name: &str, secret: &[u8]) -> Result<()> {
        let mut nonce = [0u8; NONCE];
        rand::thread_rng().fill_bytes(&mut nonce);
        let sealed = self
            .cipher
            .encrypt(
                XNonce::from_slice(&nonce),
                Payload {
                    msg: secret,
                    aad: name.as_bytes(),
                },
            )
            .map_err(|_| err("can't seal"))?;
        std::fs::create_dir_all(&self.root)?;
        write_atomic(&self.file(name), &[&nonce[..], &sealed].concat(), true)
    }

    fn delete(&self, name: &str) -> Result<()> {
        match std::fs::remove_file(self.file(name)) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e.into()),
            _ => Ok(()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn seals_opens_and_refuses_the_wrong_key_or_name() {
        let dir = std::env::temp_dir().join(format!("ld-sealed-{}", rand::random::<u64>()));
        let store = SealedFiles::new(&dir, &[7; 32]);
        assert_eq!(store.get("group.key").unwrap(), None);
        store.set("group.key", b"secret").unwrap();
        assert_eq!(
            store.get("group.key").unwrap().as_deref(),
            Some(&b"secret"[..])
        );
        let raw = std::fs::read(dir.join("group.key.sealed")).unwrap();
        assert!(!raw.windows(6).any(|w| w == b"secret"));

        assert!(SealedFiles::new(&dir, &[8; 32]).get("group.key").is_err());
        std::fs::copy(
            dir.join("group.key.sealed"),
            dir.join("identity.key.sealed"),
        )
        .unwrap();
        assert!(store.get("identity.key").is_err());

        store.delete("group.key").unwrap();
        store.delete("group.key").unwrap();
        assert_eq!(store.get("group.key").unwrap(), None);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
