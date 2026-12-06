//! Storage for spaces.
//!
//! A [`Space`](crate::space::Space) keeps all of its metadata (objects, refs,
//! index, config, reflogs) in a [`Store`]: a place that holds bytes under
//! keys, injected at construction. The space only ever gets, sets, checks,
//! lists and deletes keys, so it neither knows nor cares where they live.
//!
//! A store is either the local disk, which DUH handles itself with plain
//! blocking file I/O, or a network place reached through an opendal backend
//! (S3, WebDAV, a cloud drive, …). DUH runs no async runtime: opendal's
//! calls are futures, and plainwire's `block_on` waits for each one on the
//! calling thread. HTTP goes through plainwire's blocking transport, and
//! FTP, FTPS and SFTP through plainwire's blocking backends.

use std::future::IntoFuture;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Once};

use opendal_core::{ErrorKind, Operator, OperatorRegistry};
use plainwire_opendal::block_on;

use crate::space::SpaceResult;

/// A key a [`Store::list`] found: a value, or a directory of keys.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    key: String,
    dir: bool,
}

impl Entry {
    /// The whole key; a directory's ends with `/`.
    pub fn key(&self) -> &str {
        &self.key
    }

    /// The last part of the key, without a directory's trailing `/`.
    pub fn name(&self) -> &str {
        let key = self.key.trim_end_matches('/');
        key.rsplit('/').next().unwrap_or(key)
    }

    pub fn is_dir(&self) -> bool {
        self.dir
    }
}

/// Where a space keeps its bytes.
#[derive(Clone, Debug)]
pub struct Store(Backend);

#[derive(Clone, Debug)]
enum Backend {
    /// A folder on this machine: a space's `.duh/`, or a bare space.
    Local(Arc<PathBuf>),
    /// A network place, through opendal.
    Remote(Operator),
}

impl Store {
    /// The bytes under `key`; `None` if there are none.
    pub fn get(&self, key: &str) -> SpaceResult<Option<Vec<u8>>> {
        match &self.0 {
            Backend::Local(root) => match std::fs::read(local_path(root, key)) {
                Ok(bytes) => Ok(Some(bytes)),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
                Err(e) => Err(e.into()),
            },
            Backend::Remote(op) => match block_on(op.read(key)) {
                Ok(buf) => Ok(Some(buf.to_vec())),
                Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
                Err(e) => Err(e.into()),
            },
        }
    }

    /// Put `bytes` under `key`, replacing what was there. A reader sees the
    /// old bytes or the new ones, never part of either.
    pub fn set(&self, key: &str, bytes: Vec<u8>) -> SpaceResult<()> {
        match &self.0 {
            Backend::Local(root) => local_set(root, key, &bytes, false),
            Backend::Remote(op) => block_on(op.write(key, bytes)).map(|_| ()).map_err(Into::into),
        }
    }

    /// [`set`](Self::set), for bytes only this computer's user may read
    /// (a space's settings hold places' passwords and keys): on a local
    /// disk the file is made readable by its owner alone (mode 600) before
    /// anything is written to it. Elsewhere, an ordinary write.
    pub fn set_private(&self, key: &str, bytes: Vec<u8>) -> SpaceResult<()> {
        match &self.0 {
            Backend::Local(root) => local_set(root, key, &bytes, true),
            Backend::Remote(_) => self.set(key, bytes),
        }
    }

    /// Make the file at `key` readable by its owner alone, if it's on a
    /// local disk and others can read it (a space made before DUH did this
    /// for its settings).
    pub fn make_private(&self, key: &str) -> SpaceResult<()> {
        #[cfg(unix)]
        if let Backend::Local(root) = &self.0 {
            use std::os::unix::fs::PermissionsExt;
            let path = local_path(root, key);
            if let Ok(meta) = std::fs::metadata(&path) {
                if meta.permissions().mode() & 0o077 != 0 {
                    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))?;
                }
            }
        }
        #[cfg(not(unix))]
        let _ = key;
        Ok(())
    }

    /// Whether `key` holds bytes; for a key ending in `/`, whether that
    /// directory exists.
    pub fn has(&self, key: &str) -> SpaceResult<bool> {
        match &self.0 {
            Backend::Local(root) => {
                let path = local_path(root, key);
                Ok(if is_dir_key(key) { path.is_dir() } else { path.is_file() })
            }
            Backend::Remote(op) => block_on(op.exists(key)).map_err(Into::into),
        }
    }

    /// The keys directly inside the directory `prefix` (`""` for the top),
    /// or with `deep`, every value under it at any depth (no directories).
    /// A directory that doesn't exist lists as empty.
    pub fn list(&self, prefix: &str, deep: bool) -> SpaceResult<Vec<Entry>> {
        let prefix = dir_prefix(prefix);
        let mut entries = match &self.0 {
            Backend::Local(root) => {
                let mut out = Vec::new();
                local_list(root, &prefix, deep, &mut out)?;
                out
            }
            Backend::Remote(op) => {
                let at = if prefix.is_empty() { "/" } else { prefix.as_str() };
                let listed = match block_on(op.list_with(at).recursive(deep).into_future()) {
                    Ok(listed) => listed,
                    Err(e) if e.kind() == ErrorKind::NotFound => Vec::new(),
                    Err(e) => return Err(e.into()),
                };
                listed
                    .into_iter()
                    .map(|e| Entry {
                        key: e.path().trim_start_matches('/').to_string(),
                        dir: e.metadata().is_dir(),
                    })
                    // opendal lists a directory as one of its own entries.
                    .filter(|e| e.key != prefix && !e.key.is_empty())
                    .filter(|e| !(deep && e.dir))
                    .collect()
            }
        };
        entries.sort_by(|a, b| a.key.cmp(&b.key));
        Ok(entries)
    }

    /// Remove `key`. Removing a key that isn't there is not an error.
    pub fn delete(&self, key: &str) -> SpaceResult<()> {
        match &self.0 {
            Backend::Local(root) => match std::fs::remove_file(local_path(root, key)) {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e.into()),
                _ => Ok(()),
            },
            Backend::Remote(op) => block_on(op.delete(key)).map_err(Into::into),
        }
    }
}

/// A store on the local disk rooted at `root` (a space's `.duh/`).
pub fn local(root: &Path) -> SpaceResult<Store> {
    Ok(Store(Backend::Local(Arc::new(root.to_path_buf()))))
}

/// A store that lives in memory and is gone when dropped.
#[cfg(test)]
pub(crate) fn memory() -> Store {
    register_backends();
    Store(Backend::Remote(Operator::via_iter("memory", Vec::new()).expect("memory backend")))
}

// --- The local disk -------------------------------------------------------

/// Scratch space inside a local store for writing values whole.
const LOCAL_TMP: &str = ".tmp";

fn is_dir_key(key: &str) -> bool {
    key.is_empty() || key == "/" || key.ends_with('/')
}

/// `""` for the top, else the directory with one trailing `/`.
fn dir_prefix(prefix: &str) -> String {
    let p = prefix.trim_start_matches('/');
    if p.is_empty() || p.ends_with('/') {
        p.to_string()
    } else {
        format!("{p}/")
    }
}

fn local_path(root: &Path, key: &str) -> PathBuf {
    root.join(key.trim_start_matches('/'))
}

/// Write to a fresh file in `.tmp/`, then rename it into place: renaming
/// within one filesystem replaces the target in one step.
fn local_set(root: &Path, key: &str, bytes: &[u8], private: bool) -> SpaceResult<()> {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let dest = local_path(root, key);
    let tmp_dir = root.join(LOCAL_TMP);
    std::fs::create_dir_all(&tmp_dir)?;
    let tmp = tmp_dir.join(format!(
        "{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    write_new(&tmp, bytes, private)?;
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
    }
    if let Err(e) = std::fs::rename(&tmp, &dest) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e.into());
    }
    Ok(())
}

/// Write a new file; a private one is readable by its owner alone from
/// the moment it exists (on Unix: mode 600; on Windows, files in a user's
/// own folders are already theirs).
fn write_new(path: &Path, bytes: &[u8], private: bool) -> std::io::Result<()> {
    use std::io::Write;
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    if private {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    #[cfg(not(unix))]
    let _ = private;
    options.open(path)?.write_all(bytes)
}

fn local_list(root: &Path, prefix: &str, deep: bool, out: &mut Vec<Entry>) -> SpaceResult<()> {
    let dir = local_path(root, prefix);
    let read = match std::fs::read_dir(&dir) {
        Ok(read) => read,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e.into()),
    };
    for item in read {
        let item = item?;
        let name = item.file_name().to_string_lossy().to_string();
        if prefix.is_empty() && name == LOCAL_TMP {
            continue; // the store's own scratch space, not a key
        }
        if item.file_type()?.is_dir() {
            let key = format!("{prefix}{name}/");
            if deep {
                local_list(root, &key, true, out)?;
            } else {
                out.push(Entry { key, dir: true });
            }
        } else {
            out.push(Entry { key: format!("{prefix}{name}"), dir: false });
        }
    }
    Ok(())
}

// --- Network places -------------------------------------------------------

/// Make DUH's network backends known to opendal, and plainwire's blocking
/// HTTP transport and credential reader its defaults, once per process.
fn register_backends() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        plainwire_opendal::install_defaults();
        let r = OperatorRegistry::get();
        plainwire_opendal::register_services(r); // ftp, ftps, sftp
        opendal_service_aliyun_drive::register_aliyun_drive_service(r);
        opendal_service_alluxio::register_alluxio_service(r);
        opendal_service_azblob::register_azblob_service(r);
        opendal_service_azdls::register_azdls_service(r);
        opendal_service_azfile::register_azfile_service(r);
        opendal_service_b2::register_b2_service(r);
        opendal_service_cos::register_cos_service(r);
        opendal_service_dbfs::register_dbfs_service(r);
        opendal_service_dropbox::register_dropbox_service(r);
        opendal_service_gcs::register_gcs_service(r);
        opendal_service_gdrive::register_gdrive_service(r);
        opendal_service_github::register_github_service(r);
        opendal_service_http::register_http_service(r);
        opendal_service_ipfs::register_ipfs_service(r);
        opendal_service_ipmfs::register_ipmfs_service(r);
        opendal_service_koofr::register_koofr_service(r);
        opendal_service_lakefs::register_lakefs_service(r);
        opendal_service_obs::register_obs_service(r);
        opendal_service_onedrive::register_onedrive_service(r);
        opendal_service_oss::register_oss_service(r);
        opendal_service_pcloud::register_pcloud_service(r);
        opendal_service_s3::register_s3_service(r);
        opendal_service_seafile::register_seafile_service(r);
        opendal_service_swift::register_swift_service(r);
        opendal_service_tos::register_tos_service(r);
        opendal_service_upyun::register_upyun_service(r);
        opendal_service_vercel_blob::register_vercel_blob_service(r);
        opendal_service_webdav::register_webdav_service(r);
        opendal_service_webhdfs::register_webhdfs_service(r);
        opendal_service_yandex_disk::register_yandex_disk_service(r);
    });
}

/// The backends a URL can name in this build.
fn backends() -> std::collections::HashSet<String> {
    register_backends();
    OperatorRegistry::get().schemes()
}

/// opendal services that are databases or caches, not places for a space.
const NOT_FILESYSTEMS: &[&str] = &[
    "cacache", "cloudflare-kv", "d1", "dashmap", "etcd", "foundationdb", "foyer", "ghac", "gridfs",
    "memcached", "mini-moka", "moka", "mongodb", "mysql", "persy", "postgresql", "redb", "redis",
    "rocksdb", "sled", "sqlite", "surrealdb", "tikv", "vercel-artifacts",
];

/// Places DUH used to reach whose opendal backends were removed upstream.
const GONE: &[&str] = &["icloud"];

/// The HDFS namenode's native RPC ports. WebHDFS, which DUH speaks, is on
/// the namenode's HTTP port instead.
const HDFS_RPC_PORTS: &[u16] = &[8020, 8022, 9000];
const WEBHDFS_PORT: u16 = 9870;

/// Backend name and options for `url`, merged with `options` (which win).
///
/// The URL's scheme names an opendal backend (`s3://bucket/path`,
/// `webdav://host/path`, `yandex-disk://…`; underscores are accepted for
/// hyphens). The host, port, user info and path become the usual options
/// (`bucket` for s3/oss/…, `endpoint`, `root`, …) and query parameters are
/// passed through, so `s3://bucket/repo?region=eu-west-1` works. `options`
/// carries everything else a backend needs (credentials, region, …) under
/// opendal's option names for that backend.
///
/// `hdfs://namenode/path` goes through WebHDFS, on port 9870 unless the URL
/// names another HTTP port.
pub fn config_for_url(
    url: &str,
    options: &[(String, String)],
) -> SpaceResult<(String, Vec<(String, String)>)> {
    let parsed = url::Url::parse(url)?;
    let (scheme, mut pairs) = remote_pairs(&parsed, url)?;
    for (k, v) in options {
        upsert(&mut pairs, k, v.clone());
    }
    Ok((scheme, pairs))
}

/// Check that `url` names a known backend, without contacting it or
/// requiring a local path to exist yet.
pub fn validate_url(url: &str) -> SpaceResult<()> {
    match url::Url::parse(url) {
        Ok(u) if u.scheme() != "file" => remote_pairs(&u, url).map(|_| ()),
        _ => Ok(()),
    }
}

/// The form of `url` to save in a config: local paths become absolute (so
/// the remote works from any directory); everything else is unchanged.
pub fn normalize_url(url: &str) -> SpaceResult<String> {
    match url::Url::parse(url) {
        Err(url::ParseError::RelativeUrlWithoutBase) => {
            let path = std::env::current_dir()?.join(url);
            let path = path.canonicalize().unwrap_or(path);
            Ok(path.to_string_lossy().to_string())
        }
        _ => Ok(url.to_string()),
    }
}

/// Parse `key=value` (as given to `--option`).
pub fn parse_option(s: &str) -> SpaceResult<(String, String)> {
    match s.split_once('=') {
        Some((k, v)) if !k.trim().is_empty() => Ok((k.trim().to_string(), v.to_string())),
        _ => Err(format!("expected KEY=VALUE, got '{}'", s).into()),
    }
}

/// A store for `url` with extra backend `options` (see [`config_for_url`]).
/// Plain paths and `file://` URLs are local: a space's worktree (holding
/// `.duh/`) or the metadata directory itself.
pub fn from_url(url: &str, options: &[(String, String)]) -> SpaceResult<Store> {
    let local_path = match url::Url::parse(url) {
        Ok(u) if u.scheme() == "file" => {
            Some(u.to_file_path().map_err(|_| format!("invalid file URL '{}'", url))?)
        }
        Ok(_) => None,
        Err(url::ParseError::RelativeUrlWithoutBase) => {
            let path = PathBuf::from(url);
            Some(if path.is_absolute() { path } else { std::env::current_dir()?.join(path) })
        }
        Err(e) => return Err(Box::new(e)),
    };
    if let Some(path) = local_path {
        // A space's `.duh` folder when it has one, else the folder itself (a
        // bare space, or an empty folder the first send will start a space
        // in). Whether a space is there is for the caller to decide.
        let meta = path.join(crate::utils::SPACE_METADATA_DIR_NAME);
        return local(if meta.is_dir() { &meta } else { &path });
    }
    let (scheme, pairs) = config_for_url(url, options)?;
    Ok(Store(Backend::Remote(Operator::via_iter(scheme, pairs)?)))
}

fn upsert(pairs: &mut Vec<(String, String)>, key: &str, value: String) {
    if let Some((_, v)) = pairs.iter_mut().find(|(k, _)| k == key) {
        *v = value;
    } else {
        pairs.push((key.to_string(), value));
    }
}

/// Backends whose URL host names a bucket rather than a server.
fn host_is_bucket(scheme: &str) -> bool {
    matches!(scheme, "s3" | "gcs" | "oss" | "obs" | "cos" | "b2" | "tos")
}

/// The backend for a URL scheme, if this build has it.
fn backend_for(name: &str, url: &str) -> SpaceResult<String> {
    let name = name.replace('_', "-");
    let scheme = match name.as_str() {
        "https" => "http",
        "hdfs" => "webhdfs",
        // Supabase Storage speaks S3 (see remote_pairs).
        "supabase" => "s3",
        other => other,
    };
    if backends().contains(scheme) {
        return Ok(scheme.to_string());
    }
    if NOT_FILESYSTEMS.contains(&scheme) {
        return Err(format!(
            "'{}' isn't a backend duh supports: repositories need a filesystem-like store \
             (object storage, a file protocol or a cloud drive), not a database or cache",
            name
        )
        .into());
    }
    if GONE.contains(&scheme) {
        return Err(format!(
            "{} places can't be reached in this version of duh: opendal no longer has a backend for them",
            name
        )
        .into());
    }
    Err(format!("unknown storage scheme '{}' in '{}'", name, url).into())
}

fn remote_pairs(parsed: &url::Url, url: &str) -> SpaceResult<(String, Vec<(String, String)>)> {
    let scheme = backend_for(parsed.scheme(), url)?;
    let is_hdfs = parsed.scheme() == "hdfs";
    let mut pairs: Vec<(String, String)> = Vec::new();

    // supabase://<project>.supabase.co/<bucket>/<path> is Supabase
    // Storage's S3 endpoint; its S3 access keys and the project's region
    // come as options.
    if parsed.scheme() == "supabase" {
        let host = parsed.host_str().ok_or_else(|| format!("'{}' needs the project's host", url))?;
        let mut segments = parsed.path().trim_start_matches('/').splitn(2, '/');
        let bucket = segments.next().filter(|b| !b.is_empty()).ok_or_else(|| {
            format!("'{}' needs a bucket: supabase://<project>.supabase.co/<bucket>/<path>", url)
        })?;
        upsert(&mut pairs, "endpoint", format!("https://{}/storage/v1/s3", host));
        upsert(&mut pairs, "bucket", bucket.to_string());
        if let Some(root) = segments.next().filter(|r| !r.is_empty()) {
            upsert(&mut pairs, "root", format!("/{}", root));
        }
        for (k, v) in parsed.query_pairs() {
            upsert(&mut pairs, &k, v.into_owned());
        }
        return Ok((scheme, pairs));
    }

    if let Some(host) = parsed.host_str() {
        if host_is_bucket(&scheme) {
            upsert(&mut pairs, "bucket", host.to_string());
        } else {
            // Web protocols get an http(s) endpoint; others keep the URL's
            // own scheme.
            let proto = match scheme.as_str() {
                "webdav" => "https",
                "webhdfs" => "http",
                _ => parsed.scheme(),
            };
            let mut endpoint = format!("{}://{}", proto, host);
            match parsed.port() {
                Some(port) if is_hdfs && HDFS_RPC_PORTS.contains(&port) => {
                    return Err(format!(
                        "'{}' names the namenode's RPC port {}; duh reaches HDFS through \
                         WebHDFS, on its HTTP port (usually {})",
                        url, port, WEBHDFS_PORT
                    )
                    .into());
                }
                Some(port) => endpoint.push_str(&format!(":{}", port)),
                None if is_hdfs => endpoint.push_str(&format!(":{}", WEBHDFS_PORT)),
                None => {}
            }
            upsert(&mut pairs, "endpoint", endpoint);
        }
    }
    if !parsed.username().is_empty() {
        upsert(&mut pairs, "username", parsed.username().to_string());
        upsert(&mut pairs, "user", parsed.username().to_string());
    }
    if let Some(password) = parsed.password() {
        upsert(&mut pairs, "password", password.to_string());
    }
    let root = parsed.path();
    if !root.is_empty() && root != "/" {
        upsert(&mut pairs, "root", root.to_string());
    }
    for (k, v) in parsed.query_pairs() {
        upsert(&mut pairs, &k, v.into_owned());
    }
    Ok((scheme, pairs))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn s3_url_maps_bucket_root_and_query() {
        let (scheme, pairs) =
            config_for_url("s3://my-bucket/repos/game?region=eu-west-1", &[]).unwrap();
        assert_eq!(scheme, "s3");
        assert!(pairs.contains(&("bucket".into(), "my-bucket".into())));
        assert!(pairs.contains(&("root".into(), "/repos/game".into())));
        assert!(pairs.contains(&("region".into(), "eu-west-1".into())));
    }

    #[test]
    fn options_override_url_values() {
        let (_, pairs) = config_for_url(
            "s3://my-bucket/x?region=a",
            &[("region".into(), "b".into()), ("access_key_id".into(), "AKIA".into())],
        )
        .unwrap();
        assert!(pairs.contains(&("region".into(), "b".into())));
        assert!(pairs.contains(&("access_key_id".into(), "AKIA".into())));
    }

    #[test]
    fn webdav_url_becomes_an_https_endpoint() {
        let (scheme, pairs) =
            config_for_url("webdav://user:pw@dav.example.com:8443/remote.php/files", &[]).unwrap();
        assert_eq!(scheme, "webdav");
        assert!(pairs.contains(&("endpoint".into(), "https://dav.example.com:8443".into())));
        assert!(pairs.contains(&("username".into(), "user".into())));
        assert!(pairs.contains(&("password".into(), "pw".into())));
    }

    #[cfg(unix)]
    fn mode(dir: &Path, key: &str) -> u32 {
        use std::os::unix::fs::PermissionsExt;
        std::fs::metadata(dir.join(key)).unwrap().permissions().mode() & 0o777
    }

    #[cfg(unix)]
    #[test]
    fn private_values_are_readable_by_their_owner_alone() {
        let dir = tempfile::tempdir().unwrap();
        let store = local(dir.path()).unwrap();
        store.set_private("config", b"secret_access_key = \"x\"".to_vec()).unwrap();
        assert_eq!(mode(dir.path(), "config"), 0o600);
        // Written again, still private.
        store.set_private("config", b"y".to_vec()).unwrap();
        assert_eq!(mode(dir.path(), "config"), 0o600);
        assert_eq!(store.get("config").unwrap().unwrap(), b"y");
    }

    #[cfg(unix)]
    #[test]
    fn a_readable_file_can_be_made_private() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let store = local(dir.path()).unwrap();
        store.set("config", b"x".to_vec()).unwrap();
        std::fs::set_permissions(dir.path().join("config"), std::fs::Permissions::from_mode(0o644)).unwrap();
        store.make_private("config").unwrap();
        assert_eq!(mode(dir.path(), "config"), 0o600);
        // Nothing there is fine too.
        store.make_private("nothing").unwrap();
    }

    #[test]
    fn unknown_scheme_is_an_error() {
        let err = config_for_url("nosuchservice://x", &[]).unwrap_err().to_string();
        assert!(err.contains("unknown storage scheme"), "{}", err);
    }

    #[test]
    fn databases_and_caches_are_not_backends() {
        for url in ["redis://localhost:6379", "postgresql://db/x", "moka://", "sqlite:///tmp/x.db"] {
            let err = config_for_url(url, &[]).unwrap_err().to_string();
            assert!(err.contains("isn't a backend duh supports"), "{}: {}", url, err);
        }
    }

    #[test]
    fn hdfs_goes_through_webhdfs() {
        let (scheme, pairs) = config_for_url("hdfs://namenode/repos/x", &[]).unwrap();
        assert_eq!(scheme, "webhdfs");
        assert!(pairs.contains(&("endpoint".into(), "http://namenode:9870".into())), "{:?}", pairs);
        assert!(pairs.contains(&("root".into(), "/repos/x".into())));

        let (_, pairs) = config_for_url("hdfs://namenode:50070/x", &[]).unwrap();
        assert!(pairs.contains(&("endpoint".into(), "http://namenode:50070".into())), "{:?}", pairs);

        let err = config_for_url("hdfs://namenode:8020/x", &[]).unwrap_err().to_string();
        assert!(err.contains("WebHDFS"), "{}", err);
    }

    #[test]
    fn supabase_is_its_s3_endpoint() {
        let (scheme, pairs) =
            config_for_url("supabase://abc.supabase.co/assets/game/v1?region=eu-west-2", &[]).unwrap();
        assert_eq!(scheme, "s3");
        assert!(pairs.contains(&("endpoint".into(), "https://abc.supabase.co/storage/v1/s3".into())), "{:?}", pairs);
        assert!(pairs.contains(&("bucket".into(), "assets".into())));
        assert!(pairs.contains(&("root".into(), "/game/v1".into())));
        assert!(pairs.contains(&("region".into(), "eu-west-2".into())));
        assert!(config_for_url("supabase://abc.supabase.co/", &[]).is_err());
    }

    #[test]
    fn places_opendal_dropped_say_so() {
        let err = config_for_url("icloud://host/x", &[]).unwrap_err().to_string();
        assert!(err.contains("no longer has a backend"), "{}", err);
    }

    #[test]
    fn file_protocols_keep_their_scheme_in_the_endpoint() {
        for (url, scheme, endpoint) in [
            ("sftp://ana@host:2222/srv/game", "sftp", "sftp://host:2222"),
            ("ftp://ana:pw@host/game", "ftp", "ftp://host"),
            ("ftps://host:990/game", "ftps", "ftps://host:990"),
        ] {
            let (got, pairs) = config_for_url(url, &[]).unwrap();
            assert_eq!(got, scheme, "{}", url);
            assert!(pairs.contains(&("endpoint".into(), endpoint.into())), "{}: {:?}", url, pairs);
        }
        let (_, pairs) = config_for_url("sftp://ana@host/srv/game", &[]).unwrap();
        assert!(pairs.contains(&("user".into(), "ana".into())));
        assert!(pairs.contains(&("root".into(), "/srv/game".into())));
    }

    #[test]
    fn http_urls_keep_their_protocol() {
        for (url, endpoint) in [
            ("http://host:8080/repo", "http://host:8080"),
            ("https://cdn.example.com/repo", "https://cdn.example.com"),
        ] {
            let (scheme, pairs) = config_for_url(url, &[]).unwrap();
            assert_eq!(scheme, "http");
            assert!(pairs.contains(&("endpoint".into(), endpoint.into())), "{:?}", pairs);
            assert!(pairs.contains(&("root".into(), "/repo".into())));
        }
    }

    /// Every compiled-in backend accepts a URL of its own scheme (options
    /// may still be needed to actually connect).
    #[test]
    fn every_backend_has_a_url_form() {
        let all = backends();
        assert!(all.len() >= 33, "{:?}", all);
        for scheme in all {
            let url = format!("{}://host/root", scheme);
            let (got, _) = config_for_url(&url, &[]).unwrap_or_else(|e| panic!("{}: {}", url, e));
            // https:// is the http backend, keeping the protocol in its endpoint.
            let want = if scheme == "https" { "http" } else { scheme.as_str() };
            assert_eq!(got, want, "{}", url);
        }
    }

    /// The same calls behave the same on the local disk and on a backend.
    #[test]
    fn local_and_backend_stores_agree() {
        let dir = tempfile::tempdir().unwrap();
        for store in [local(dir.path()).unwrap(), memory()] {
            assert_eq!(store.get("config").unwrap(), None);
            assert!(!store.has("objects/").unwrap());
            assert!(store.list("objects/", false).unwrap().is_empty());

            store.set("config", b"x".to_vec()).unwrap();
            store.set("objects/abc/def", b"one".to_vec()).unwrap();
            store.set("objects/abc/123", b"two".to_vec()).unwrap();
            store.set("objects/fff/000", b"three".to_vec()).unwrap();

            assert_eq!(store.get("objects/abc/def").unwrap().unwrap(), b"one");
            assert!(store.has("config").unwrap());
            assert!(store.has("objects/").unwrap());
            assert!(!store.has("objects/zzz/000").unwrap());

            let top: Vec<_> = store.list("", false).unwrap().iter().map(|e| e.key().to_string()).collect();
            assert_eq!(top, ["config", "objects/"], "{:?}", store);
            let dirs: Vec<_> = store.list("objects/", false).unwrap();
            assert_eq!(dirs.iter().map(|e| e.name()).collect::<Vec<_>>(), ["abc", "fff"]);
            assert!(dirs.iter().all(|e| e.is_dir()));
            let deep: Vec<_> = store.list("objects", true).unwrap().iter().map(|e| e.key().to_string()).collect();
            assert_eq!(deep, ["objects/abc/123", "objects/abc/def", "objects/fff/000"]);

            store.set("config", b"y".to_vec()).unwrap();
            assert_eq!(store.get("config").unwrap().unwrap(), b"y");
            store.delete("objects/abc/def").unwrap();
            store.delete("objects/abc/def").unwrap();
            assert_eq!(store.get("objects/abc/def").unwrap(), None);
        }
    }
}
