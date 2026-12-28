use async_trait::async_trait;
use fm_adapter::{remote_child, remote_entry, Input, Output, Remote};
use fm_model::{CoreError, FileEntry, FileKind};
use futures_util::StreamExt;
use percent_encoding::percent_decode_str;
use reqwest::{Client, Method, RequestBuilder, Response, StatusCode, Url};
use std::time::{Duration, UNIX_EPOCH};
use tokio::io::AsyncWriteExt;
use tokio_util::io::ReaderStream;

const PROPERTIES: &str = r#"<?xml version="1.0" encoding="utf-8"?>
<d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/></d:prop></d:propfind>"#;

fn protocol(detail: impl Into<String>) -> CoreError {
    CoreError::Protocol {
        detail: detail.into(),
    }
}
fn transport(err: reqwest::Error) -> CoreError {
    CoreError::Io {
        detail: err.without_url().to_string(),
    }
}

fn decode_path(url: &Url) -> Result<String, CoreError> {
    let mut result = String::new();
    for part in url
        .path_segments()
        .ok_or_else(|| protocol("Invalid WebDAV URL"))?
        .filter(|p| !p.is_empty())
    {
        let leaf = percent_decode_str(part)
            .decode_utf8()
            .map_err(|_| protocol("Invalid UTF-8 in WebDAV path"))?;
        result = remote_child(&result, &leaf)?;
    }
    if result.is_empty() {
        result.push('/');
    }
    Ok(result)
}

pub struct DavSession {
    client: Client,
    base: Url,
    root: String,
    user: Option<String>,
    secret: Option<String>,
}

impl DavSession {
    pub fn new(
        address: &str,
        user: Option<String>,
        secret: Option<String>,
    ) -> Result<Self, CoreError> {
        let mut base = Url::parse(address.trim()).map_err(|_| protocol("Invalid WebDAV URL"))?;
        if !matches!(base.scheme(), "http" | "https")
            || base.host().is_none()
            || !base.username().is_empty()
            || base.password().is_some()
            || base.query().is_some()
            || base.fragment().is_some()
        {
            return Err(protocol(
                "WebDAV requires an HTTP(S) URL without credentials, query or fragment",
            ));
        }
        if base.scheme() == "http"
            && (user.is_some() || secret.is_some())
            && !base
                .host_str()
                .is_some_and(|host| matches!(host, "127.0.0.1" | "[::1]"))
        {
            return Err(protocol("Use HTTPS for authenticated WebDAV"));
        }
        if !base.path().ends_with('/') {
            base.path_segments_mut()
                .map_err(|_| protocol("Invalid WebDAV root"))?
                .push("");
        }
        let root = decode_path(&base)?;
        let client = Client::builder()
            .connect_timeout(Duration::from_secs(12))
            .read_timeout(Duration::from_secs(45))
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(transport)?;
        Ok(Self {
            client,
            base,
            root,
            user,
            secret,
        })
    }

    fn url(&self, path: &str, collection: bool) -> Result<Url, CoreError> {
        let mut url = self.base.clone();
        if path != "/" {
            let mut segments = url
                .path_segments_mut()
                .map_err(|_| protocol("Invalid WebDAV root"))?;
            segments.pop_if_empty();
            for name in path.trim_start_matches('/').split('/') {
                if matches!(name, "" | "." | "..") || name.contains('\0') {
                    return Err(protocol("Invalid WebDAV name"));
                }
                segments.push(name);
            }
            if collection {
                segments.push("");
            }
        }
        Ok(url)
    }

    fn request(&self, method: &'static [u8], url: Url) -> RequestBuilder {
        let req = self
            .client
            .request(Method::from_bytes(method).expect("static DAV method"), url);
        if let Some(user) = &self.user {
            req.basic_auth(user, self.secret.as_deref())
        } else {
            req
        }
    }

    async fn send(&self, req: RequestBuilder, path: &str) -> Result<Response, CoreError> {
        let request = req.build().map_err(transport)?;
        let properties = request.method().as_str() == "PROPFIND";
        let response = self.client.execute(request).await.map_err(transport)?;
        let status = response.status();
        match status {
            StatusCode::NOT_FOUND => Err(CoreError::NotFound {
                path: path.to_owned(),
            }),
            StatusCode::UNAUTHORIZED => Err(CoreError::AuthRequired {
                device_id: "WebDAV".into(),
            }),
            StatusCode::FORBIDDEN => Err(CoreError::PermissionDenied {
                detail: path.into(),
            }),
            StatusCode::MULTI_STATUS if !properties => Err(protocol("Incomplete WebDAV operation")),
            _ if status.is_success() => Ok(response),
            _ => Err(protocol(format!("WebDAV {status} ({path})"))),
        }
    }

    async fn props(&self, path: &str, children: bool) -> Result<Vec<FileEntry>, CoreError> {
        let url = self.url(path, children)?;
        let req = self
            .request(b"PROPFIND", url.clone())
            .header("Depth", if children { "1" } else { "0" })
            .header("Content-Type", "application/xml; charset=utf-8")
            .body(PROPERTIES);
        let mut response = self.send(req, path).await?;
        let mut xml = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(transport)? {
            if xml.len() + chunk.len() > 64 * 1024 * 1024 {
                return Err(protocol("WebDAV directory metadata is too large"));
            }
            xml.extend_from_slice(&chunk);
        }
        self.parse(
            &url,
            path,
            children,
            std::str::from_utf8(&xml).map_err(|_| protocol("Invalid XML encoding"))?,
        )
    }

    fn parse(
        &self,
        request: &Url,
        path: &str,
        children: bool,
        xml: &str,
    ) -> Result<Vec<FileEntry>, CoreError> {
        let doc =
            roxmltree::Document::parse(xml).map_err(|e| protocol(format!("WebDAV XML: {e}")))?;
        if !doc.root_element().has_tag_name("multistatus") {
            return Err(protocol("Expected WebDAV multistatus"));
        }
        let mut entries = Vec::new();
        let mut seen = std::collections::HashSet::new();
        let mut saw_directory = false;
        for item in doc
            .root_element()
            .children()
            .filter(|n| n.has_tag_name("response"))
        {
            let Some(href) = item
                .children()
                .find(|n| n.has_tag_name("href"))
                .and_then(|n| n.text())
            else {
                continue;
            };
            let url = request
                .join(href)
                .map_err(|_| protocol("Invalid WebDAV href"))?;
            if url.origin() != self.base.origin() {
                continue;
            }
            let full = decode_path(&url)?;
            let relative = if full == self.root {
                "/"
            } else if let Some(rest) = full
                .strip_prefix(self.root.trim_end_matches('/'))
                .filter(|s| s.starts_with('/'))
            {
                rest
            } else {
                continue;
            };
            let is_self = relative == path;
            let prefix = path.trim_end_matches('/');
            let direct_child = relative
                .rsplit_once('/')
                .is_some_and(|(dir, name)| dir == prefix && !name.is_empty());
            if !is_self && (!children || !direct_child) {
                continue;
            }
            let mut folder = false;
            let mut modified = 0;
            let mut size = 0;
            let mut accepted = false;
            for block in item.children().filter(|n| n.has_tag_name("propstat")) {
                let status = block
                    .children()
                    .find(|n| n.has_tag_name("status"))
                    .and_then(|n| n.text())
                    .unwrap_or_default();
                if !status
                    .split_whitespace()
                    .nth(1)
                    .is_some_and(|code| code.starts_with('2'))
                {
                    continue;
                }
                accepted = true;
                for prop in block
                    .children()
                    .filter(|n| n.has_tag_name("prop"))
                    .flat_map(|n| n.children())
                    .filter(|n| n.is_element())
                {
                    let text = prop.text().unwrap_or("").trim();
                    match prop.tag_name().name() {
                        "resourcetype" => {
                            folder = prop.children().any(|n| n.has_tag_name("collection"))
                        }
                        "getcontentlength" => size = text.parse().unwrap_or_default(),
                        "getlastmodified" => {
                            modified = httpdate::parse_http_date(text)
                                .ok()
                                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                                .map_or(0, |t| t.as_secs() as i64)
                        }
                        _ => {}
                    }
                }
            }
            if !accepted {
                return Err(protocol(format!("Cannot read properties for {relative}")));
            }
            if is_self && children {
                saw_directory = folder;
                continue;
            }
            if seen.insert(relative.to_owned()) {
                entries.push(remote_entry(
                    relative.into(),
                    if folder {
                        FileKind::Dir
                    } else {
                        FileKind::File
                    },
                    size,
                    modified,
                    None,
                ));
            }
        }
        if children && !saw_directory && entries.is_empty() {
            return Err(protocol("Missing WebDAV directory response"));
        }
        Ok(entries)
    }
}

#[async_trait]
impl Remote for DavSession {
    async fn list(&self, path: &str) -> Result<Vec<FileEntry>, CoreError> {
        self.props(path, true).await
    }
    async fn stat(&self, path: &str) -> Result<Option<FileEntry>, CoreError> {
        match self.props(path, false).await {
            Ok(mut entries) => entries
                .pop()
                .map(Some)
                .ok_or_else(|| protocol("Missing WebDAV properties")),
            Err(CoreError::NotFound { .. }) => Ok(None),
            Err(e) => Err(e),
        }
    }
    async fn read_into(&self, path: &str, mut sink: Output) -> Result<(), CoreError> {
        let req = self.request(b"GET", self.url(path, false)?);
        let mut data = self.send(req, path).await?.bytes_stream();
        while let Some(chunk) = data.next().await {
            sink.write_all(&chunk.map_err(transport)?)
                .await
                .map_err(|e| protocol(e.to_string()))?;
        }
        sink.shutdown().await.map_err(|e| protocol(e.to_string()))
    }
    async fn write_new(&self, path: &str, data: Input, length: u64) -> Result<(), CoreError> {
        let body = reqwest::Body::wrap_stream(ReaderStream::with_capacity(data, 128 * 1024));
        let req = self
            .request(b"PUT", self.url(path, false)?)
            .header("If-None-Match", "*")
            .header("Content-Length", length)
            .body(body);
        self.send(req, path).await?;
        Ok(())
    }
    async fn mkdir(&self, path: &str) -> Result<(), CoreError> {
        self.send(self.request(b"MKCOL", self.url(path, true)?), path)
            .await?;
        Ok(())
    }
    async fn rename(&self, path: &str, dest: &str) -> Result<(), CoreError> {
        let req = self
            .request(b"MOVE", self.url(path, false)?)
            .header("Destination", self.url(dest, false)?.as_str())
            .header("Overwrite", "F");
        self.send(req, path).await?;
        Ok(())
    }
    async fn remove(&self, path: &str, directory: bool) -> Result<(), CoreError> {
        self.send(self.request(b"DELETE", self.url(path, directory)?), path)
            .await?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reject_insecure_credentials() {
        assert!(DavSession::new(
            "http://host/dav/",
            Some("account".into()),
            Some("secret".into())
        )
        .is_err());
    }

    #[test]
    fn escaped_names_and_scope() {
        let s = DavSession::new("https://host/root%20name", None, None).unwrap();
        let url = s.url("/a #", true).unwrap();
        assert_eq!(url.as_str(), "https://host/root%20name/a%20%23/");
        let xml = r#"<D:multistatus xmlns:D="DAV:"><D:response><D:href>/root%20name/a%20%23/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        <D:response><D:href>x%20%26%20y.txt</D:href><D:propstat><D:prop><D:getcontentlength>42</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        <D:response><D:href>https://other/root%20name/a%20%23/evil</D:href><D:propstat><D:prop/><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>"#;
        let rows = s.parse(&url, "/a #", true, xml).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].path, "/a #/x & y.txt");
        assert_eq!(rows[0].size, 42);
        assert!(s.url("/../outside", false).is_err());
        assert!(DavSession::new("https://user:secret@host/", None, None).is_err());
        assert!(DavSession::new("https://host/?key=x", None, None).is_err());
    }
}
