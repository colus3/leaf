//! 열린 볼트 상태. 스캔·위키링크·검색·git은 모두 `leaf-core`를 호출한다.

use leaf_core::Vault;
use serde::Serialize;
use std::sync::{Mutex, MutexGuard};

#[derive(Default)]
pub struct VaultState(Mutex<Option<Vault>>);

#[derive(Serialize)]
pub struct VaultInfo {
    pub root: String,
    pub name: String,
    /// 홈 문서의 상대 경로
    pub home: Option<String>,
}

impl VaultState {
    pub fn lock(&self) -> MutexGuard<'_, Option<Vault>> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn open(&self, path: &str) -> Result<VaultInfo, leaf_core::LeafError> {
        let vault = Vault::open(path)?;
        let root = vault.root().to_path_buf();
        let info = VaultInfo {
            root: root.to_string_lossy().into_owned(),
            name: root
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_else(|| root.to_string_lossy().into_owned()),
            home: vault.home(),
        };
        *self.lock() = Some(vault);
        Ok(info)
    }

    /// 볼트 상대 경로의 실제 경로. 볼트 밖 경로는 core가 거부한다.
    pub fn abs_path(&self, rel: &str) -> Option<std::path::PathBuf> {
        self.lock().as_ref()?.abs_path(rel).ok()
    }

    pub fn resolve_wikilink(&self, name: &str) -> Option<String> {
        self.lock().as_ref()?.resolve_wikilink(name)
    }
}
