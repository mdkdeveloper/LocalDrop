//! The system's secure storage for the device and group keys (feature `system-keys`):
//! Windows Credential Manager (encrypted with DPAPI for the user), the macOS / iOS
//! Keychain, the Secret Service on Linux. Android keeps them in a Keystore-wrapped file
//! from the app (M6c).

use std::path::Path;

use keyring::Entry;
use localdrop_core::{Error, Result};

use crate::settings::SecretStore;

const SERVICE: &str = "LocalDrop";

/// Entries are named `<name> <state folder>`, so two state folders (e.g. a second
/// instance with `LOCALDROP_HOME`) don't share keys.
pub(crate) struct SystemKeys {
    scope: String,
}

impl SystemKeys {
    pub(crate) fn new(root: &Path) -> Self {
        Self {
            scope: root.to_string_lossy().into_owned(),
        }
    }

    fn entry(&self, name: &str) -> Result<Entry> {
        Entry::new(SERVICE, &format!("{name} {}", self.scope)).map_err(err)
    }
}

fn err(e: keyring::Error) -> Error {
    Error::Protocol(format!("secure storage: {e}"))
}

impl SecretStore for SystemKeys {
    fn get(&self, name: &str) -> Result<Option<Vec<u8>>> {
        match self.entry(name)?.get_secret() {
            Ok(s) => Ok(Some(s)),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(e) => Err(err(e)),
        }
    }

    fn set(&self, name: &str, secret: &[u8]) -> Result<()> {
        self.entry(name)?.set_secret(secret).map_err(err)
    }

    fn delete(&self, name: &str) -> Result<()> {
        match self.entry(name)?.delete_credential() {
            Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
            Err(e) => Err(err(e)),
        }
    }
}
