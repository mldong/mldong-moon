// S3 兼容对象存储后端（moon-file-storage-s3 适配 mldong/moon-s3 SDK）——FileStorage 端口的
// 第二个实现。mldong-moon 换对象存储 = 切 env（MLDONG_STORAGE_PLATFORM=s3|minio + MLDONG_S3_*），
// service/controller 零改动；直传三端点在本后端上真兑现（presign PUT → stat 校验 → 回填）。
// 与 GoFrame s3_storage.go 同形：预签名/stat 走高层件，签名与协议形状在 moon-s3 SDK。
//
// 构造注：moon-s3 的 Client 持 `&Transport`，引用不能随结构体逃逸（平台/客户端跨方法持有
// transport 会造成悬垂）——所以 transport+client+platform 三件套**按调用现拼**，全部请求走
// `with_platform` / `with_client` 续体：transport 的局部作用域包住整个调用，用完即弃。
// 代价是每次请求新建连接（无跨请求复用）；正确性优先，连接复用留到端口升级轮。

///|
/// S3 后端配置（全部来自 env；凭据不进代码、不进仓库）
pub(all) struct S3StorageConfig {
  /// 平台名（落 sys_file_info.platform；minio/s3 都走 S3 协议）
  platform : String
  /// endpoint（host:port；path-style 寻址）
  endpoint : String
  region : String
  access_key : String
  secret_key : String
  bucket : String
  /// 客户端可达的对象 url 前缀（http(s)://{endpoint}/{bucket}，可被 CDN/自定义域名覆盖）
  domain : String
  /// canned ACL 写入由端点决定（MinIO 实测 501 NotImplemented）——默认关
  supports_acl : Bool
  /// 直传凭证默认有效期（秒）
  expires_seconds : Int
}

///|
fn env_or(key : String, default : String) -> String {
  match @env.get_env_var(key) {
    Some(v) => if v.is_empty() { default } else { v }
    None => default
  }
}

///|
/// 读链：env（与 boot2 application.yml / goframe config.yaml upload.minio.* 同源同默认）
pub fn S3StorageConfig::from_env() -> S3StorageConfig {
  let endpoint = env_or("MLDONG_S3_ENDPOINT", "127.0.0.1:9000")
  let bucket = env_or("MLDONG_S3_BUCKET", "mldong")
  let secure = env_or("MLDONG_S3_SECURE", "false").trim().to_owned().to_lower() == "true"
  let default_domain = (if secure { "https://" } else { "http://" }) + endpoint + "/" + bucket
  let expires_seconds = match @env.get_env_var("MLDONG_S3_EXPIRES_SECONDS") {
    Some(v) =>
      try {
        let n : Int = @string.parse_int(v.trim())
        if n > 0 { n } else { DIRECT_UPLOAD_DEFAULT_EXPIRES }
      } catch {
        _ => DIRECT_UPLOAD_DEFAULT_EXPIRES
      }
    None => DIRECT_UPLOAD_DEFAULT_EXPIRES
  }
  {
    platform: env_or("MLDONG_STORAGE_PLATFORM", "s3"),
    endpoint,
    region: env_or("MLDONG_S3_REGION", "us-east-1"),
    access_key: env_or("MLDONG_S3_ACCESS_KEY", ""),
    secret_key: env_or("MLDONG_S3_SECRET_KEY", ""),
    bucket,
    domain: env_or("MLDONG_S3_DOMAIN", default_domain),
    supports_acl: env_or("MLDONG_S3_SUPPORTS_ACL", "false").trim().to_owned().to_lower() == "true",
    expires_seconds,
  }
}

///|
pub(all) struct S3Storage {
  config : S3StorageConfig
}

///|
pub fn S3Storage::make(config : S3StorageConfig) -> S3Storage {
  { config, }
}

///|
fn S3Storage::sdk_config(self : S3Storage) -> @s3sdk.Config {
  @s3sdk.Config::new(
    self.config.endpoint,
    self.config.region,
    @s3sdk.Credentials::new(self.config.access_key, self.config.secret_key),
  )
}

///|
/// 现拼 moon-file-storage 适配层，交给续体：transport 的作用域包住 run 全程，
/// client/platform 对 transport 的引用在 run 结束时一并失效——不逃逸、不悬垂
async fn[T] S3Storage::with_platform(
  self : S3Storage,
  run : async (@fs3.S3Platform) -> T raise @fsmodel.StorageError,
) -> T raise @fsmodel.StorageError {
  let transport = @transport.AsyncHttpTransport::new()
  let platform = @fs3.S3Platform::new(@fs3.S3PlatformConfig::{
    platform: self.config.platform,
    bucket: self.config.bucket,
    base_path: "",
    supports_acl: self.config.supports_acl,
    domain: Some(self.config.domain),
    client: @s3sdk.Client::new(self.sdk_config(), transport),
  })
  run(platform)
}

///|
/// 同上，只要裸 SDK client（Range 读回这类平台端口没暴露的请求）
async fn[T] S3Storage::with_client(
  self : S3Storage,
  run : async (@s3sdk.Client) -> T raise @s3sdk.S3Error,
) -> T raise @s3sdk.S3Error {
  let transport = @transport.AsyncHttpTransport::new()
  let client = @s3sdk.Client::new(self.sdk_config(), transport)
  run(client)
}

///|
/// moon-file-storage 端口错误 → 本栈统一错误（业务失败/内部故障分档）
fn s3_err(e : @fsmodel.StorageError) -> @core.MldongError {
  match e {
    InvalidInput(m) => @core.MldongError::InvalidParam(m)
    NotSupported(m) => @core.MldongError::InvalidParam(m)
    NotFound(_) => @core.MldongError::InvalidParam("文件不存在")
    Platform(m) => @core.MldongError::Internal("对象存储: " + m)
    Recorder(m) => @core.MldongError::Internal("对象存储: " + m)
  }
}

///|
/// moon-s3 SDK 错误 → 本栈统一错误；404/NoSuchKey 归一成「文件不存在」
fn s3_sdk_err(e : @s3sdk.S3Error) -> @core.MldongError {
  match e {
    Service(details) =>
      if details.status_code == 404 {
        @core.MldongError::InvalidParam("文件不存在")
      } else {
        @core.MldongError::Internal(
          "对象存储 s3 \{details.status_code} \{details.code}: \{details.message}",
        )
      }
    InvalidConfig(m) => @core.MldongError::Internal("对象存储配置: " + m)
    InvalidRequest(m) => @core.MldongError::InvalidParam(m)
    Signing(_) => @core.MldongError::Internal("对象存储签名失败")
    Transport(_) => @core.MldongError::Internal("对象存储传输失败")
  }
}

///|
fn transport_err(e : @transport.TransportError) -> @core.MldongError {
  match e {
    Network(m) => @core.MldongError::Internal("对象存储网络: " + m)
    Timeout => @core.MldongError::Internal("对象存储超时")
    InvalidRequest(m) => @core.MldongError::Internal("对象存储请求: " + m)
    InvalidResponse(m) => @core.MldongError::Internal("对象存储应答: " + m)
  }
}

///|
/// 对象键去首斜杠（本栈台账 path 存 /ym/stored，键存 ym/stored；两形态都要能进 SDK）
fn strip_key_slash(key : String) -> String {
  if key.has_prefix("/") { key[1:].to_owned() } else { key }
}

///|
fn trim_trailing(text : String) -> String {
  let mut end = text.length()
  while end > 0 && text[end - 1] == '/' {
    end = end - 1
  }
  text[:end].to_owned()
}

///|
/// 台账对象 → moon-file-storage 草稿（路径坐标在 StoredObject 上）
fn S3Storage::s3_draft(self : S3Storage, object : StoredObject) -> @fsmodel.FileInfo {
  @fsmodel.FileInfo::draft(self.config.platform, object.base_path, object.filename, object.ext)
}

///|
/// 给草稿打 path 章（stamp 其余字段保留）
fn s3_with_key(info : @fsmodel.FileInfo, key : String) -> @fsmodel.FileInfo {
  info.stamped(@fsmodel.Stamp::{
    platform: None,
    path: Some(key),
    url: None,
    size: None,
    create_time: None,
    upload_id: None,
    upload_status: None,
    user_metadata: None,
  })
}

///|
/// 给草稿打 upload_id 章
fn s3_with_upload(info : @fsmodel.FileInfo, upload_id : String) -> @fsmodel.FileInfo {
  info.stamped(@fsmodel.Stamp::{
    platform: None,
    path: None,
    url: None,
    size: None,
    create_time: None,
    upload_id: Some(upload_id),
    upload_status: None,
    user_metadata: None,
  })
}

///|
pub impl FileStorage for S3Storage with fn platform_name(self) -> String {
  self.config.platform
}

///|
pub impl FileStorage for S3Storage with fn is_support_multipart(self) -> Bool {
  let _ = self
  true
}

///|
pub impl FileStorage for S3Storage with fn plan_object(self, original_filename, ym) {
  self.plan_object_with_id(@core.next_id().to_string(), original_filename, ym)
}

///|
/// S3 的 base_path 是**桶内目录段**（ym），不是磁盘根——url 由 domain 派生，客户端可达
pub impl FileStorage for S3Storage with fn plan_object_with_id(self, object_id, original_filename, ym) {
  let ext = filename_ext(original_filename)
  let stored = object_id + (if ext.is_empty() { "" } else { "." + ext })
  {
    object_id,
    ext,
    filename: stored,
    base_path: ym,
    path: "/" + ym + "/" + stored,
    url: trim_trailing(self.config.domain) + "/" + ym + "/" + stored,
  }
}

///|
pub impl FileStorage for S3Storage with fn object_url(self, object_key) {
  trim_trailing(self.config.domain) + "/" + strip_key_slash(object_key)
}

///|
pub impl FileStorage for S3Storage with fn put_object(self, object, content) {
  let saved = self.with_platform(async fn(p) raise @fsmodel.StorageError {
    p.save(self.s3_draft(object), @fsmodel.UploadSource::Bytes(content))
  }) catch {
    e => raise s3_err(e)
  }
  match saved {
    Some(_) => ()
    None => raise @core.MldongError::Internal("对象存储拒写: " + object.filename)
  }
}

///|
/// 分块读回（Range 请求）：调用方从 0 起循环取，取到短块即结束（受控下载同款契约）
pub impl FileStorage for S3Storage with fn read_object(self, object_key, offset, length) {
  let key = strip_key_slash(object_key)
  let end = offset + length.to_int64() - 1L
  let range = "bytes=" + offset.to_string() + "-" + end.to_string()
  let response = self.with_client(async fn(c) raise @s3sdk.S3Error {
    c.get_object({ bucket: self.config.bucket, key, range: Some(range) })
  }) catch {
    e => raise s3_sdk_err(e)
  }
  let body = response.body
  let merged : Array[Byte] = []
  let mut remaining = length
  while remaining > 0 {
    let want = if remaining < 65536 { remaining } else { 65536 }
    let chunk = body.read(want) catch {
      e => {
        body.close()
        raise transport_err(e)
      }
    }
    match chunk {
      None => {
        body.close()
        break
      }
      Some(data) => {
        for b in data {
          merged.push(b)
        }
        remaining = remaining - data.length()
      }
    }
  }
  body.close()
  Bytes::from_array(merged)
}

///|
/// 删对象（S3 DELETE 幂等：不存在也 204）
pub impl FileStorage for S3Storage with fn remove_object(self, object) {
  let key = @fsmodel.object_key(object.base_path, object.filename)
  let info = s3_with_key(self.s3_draft(object), key)
  let _ = self.with_platform(async fn(p) raise @fsmodel.StorageError {
    p.delete(info)
  }) catch {
    e => raise s3_err(e)
  }
}

///|
/// 生成客户端直传凭证（§3.5）：限对象 key、限 TTL 的预签名 PUT；响应不携带 AK/SK
pub impl FileStorage for S3Storage with fn presign_upload(self, object_key, content_type, expires_seconds) {
  let raw = if expires_seconds <= 0 { self.config.expires_seconds } else { expires_seconds }
  let ttl = if raw <= 0 {
    DIRECT_UPLOAD_DEFAULT_EXPIRES
  } else if raw > 604800 {
    604800
  } else {
    raw
  }
  let info = s3_with_key(
    @fsmodel.FileInfo::draft(self.config.platform, "", "", ""),
    strip_key_slash(object_key),
  )
  let url = self.with_platform(fn(p) raise @fsmodel.StorageError {
    p.presigned_url(info, @fsmodel.PresignMethod::Put, ttl)
  }) catch {
    e => raise s3_err(e)
  }
  {
    upload_method: "PUT",
    upload_url: url,
    upload_headers: { "Content-Type": content_type },
    upload_fields: Map([]),
    file_field_name: "file",
    expires_in: ttl,
  }
}

///|
/// stat：对象不存在（404/NoSuchKey）返回 None，真故障外抛——service 译成「直传文件不存在」
pub impl FileStorage for S3Storage with fn stat_object(self, object_key) {
  let url = self.object_url(object_key)
  let got = self.with_platform(async fn(p) raise @fsmodel.StorageError {
    p.get_file(url)
  }) catch {
    e => raise s3_err(e)
  }
  match got {
    Some(info) => info.size
    None => None
  }
}

///|
/// 分片会话号 = 平台真实 uploadId（CreateMultipartUpload）
pub impl FileStorage for S3Storage with fn initiate_multipart(self, object) {
  let started = self.with_platform(async fn(p) raise @fsmodel.StorageError {
    p.init_multipart(self.s3_draft(object))
  }) catch {
    e => raise s3_err(e)
  }
  match started.upload_id {
    Some(id) => id
    None => raise @core.MldongError::Internal("对象存储未返回分片会话号")
  }
}

///|
/// 落一枚分片（S3 UploadPart：Content-Length 由 Bytes 形态自带，无长度声明会被端点拒）
pub impl FileStorage for S3Storage with fn put_part(self, upload_id, object, part_number, content) {
  let info = s3_with_upload(
    s3_with_key(
      self.s3_draft(object),
      @fsmodel.object_key(object.base_path, object.filename),
    ),
    upload_id,
  )
  let _ = self.with_platform(async fn(p) raise @fsmodel.StorageError {
    p.upload_part(info, part_number, @fsmodel.UploadSource::Bytes(content))
  }) catch {
    e => raise s3_err(e)
  }
}

///|
/// 合并：服务端是权威——ListParts 拉已传分片（含 etag）→ CompleteMultipartUpload → stat 回读真实字节数
pub impl FileStorage for S3Storage with fn merge_parts(self, upload_id, object, _part_numbers) {
  let key = @fsmodel.object_key(object.base_path, object.filename)
  let info = s3_with_upload(s3_with_key(self.s3_draft(object), key), upload_id)
  let merged = self.with_platform(async fn(p) raise @fsmodel.StorageError {
    let parts : Array[@fsmodel.FilePartInfo] = []
    let mut marker = 0
    let mut more = true
    while more {
      let page = p.list_parts(info, marker)
      for part in page.parts {
        parts.push(part)
      }
      more = page.is_truncated
      match page.next_part_number_marker {
        Some(next) => marker = next.to_int()
        None => more = false
      }
    }
    p.complete_multipart(info, parts)
  }) catch {
    e => raise s3_err(e)
  }
  match merged.size {
    Some(size) => size
    None => raise @core.MldongError::Internal("对象存储合并后读不到大小: " + key)
  }
}

///|
/// 取消分片（AbortMultipartUpload；会话不存在时由 SDK/端点给出真实错误，不清洗成"成功"）
pub impl FileStorage for S3Storage with fn discard_parts(self, upload_id, object) {
  let info = s3_with_upload(
    s3_with_key(
      self.s3_draft(object),
      @fsmodel.object_key(object.base_path, object.filename),
    ),
    upload_id,
  )
  self.with_platform(async fn(p) raise @fsmodel.StorageError {
    p.abort_multipart(info)
  }) catch {
    e => raise s3_err(e)
  }
}

///|
pub extend S3Storage with FileStorage::{
  platform_name,
  is_support_multipart,
  plan_object,
  plan_object_with_id,
  object_url,
  put_object,
  read_object,
  remove_object,
  presign_upload,
  stat_object,
  initiate_multipart,
  put_part,
  merge_parts,
  discard_parts,
}
