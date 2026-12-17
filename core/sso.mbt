// 跨系统单点登录（SSO）核心：配置解析、HS256 一次性票据、防重放键推导。
// 语义对齐 Java/Python/PHP/Go/Rust/C# 各栈实现（错误码 10041012~10041022 全栈统一）。
// 纯计算件（零 web/ORM/Redis）；Redis 消费与自动建号编排在 sys service 层。

///|
pub(all) suberror SsoError {
  SsoFail(Int, String)
}

///|
pub fn SsoError::code(self : SsoError) -> Int {
  match self {
    SsoFail(code, _) => code
  }
}

///|
pub fn SsoError::message(self : SsoError) -> String {
  match self {
    SsoFail(_, msg) => msg
  }
}

///|
pub const SSO_ENABLED_KEY : String = "SSO_ENABLED"

///|
pub const SSO_CONFIG_KEY : String = "SSO_CONFIG"

///|
pub const SSO_VERIFY_KEY : String = "SSO_VERIFY_KEY"

///|
pub const SSO_VERIFY_KEY_PREFIX : String = "SSO_VERIFY_KEY_"

///|
const DEFAULT_TTL : Int64 = 60L

///|
const MAX_TTL : Int64 = 600L

///|
const CLOCK_SKEW : Int64 = 5L

///|
const REPLAY_BUFFER : Int64 = 120L

///|
const REPLAY_PREFIX : String = "sso:ticket:"

///|
pub fn fail_disabled() -> SsoError {
  SsoFail(10041012, "单点登录未启用")
}

///|
pub fn fail_config() -> SsoError {
  SsoFail(10041013, "单点登录配置无效")
}

///|
pub fn fail_target() -> SsoError {
  SsoFail(10041014, "目标系统配置无效或不存在")
}

///|
pub fn fail_ticket() -> SsoError {
  SsoFail(10041015, "单点登录票据无效")
}

///|
pub fn fail_expired() -> SsoError {
  SsoFail(10041016, "单点登录票据已过期")
}

///|
pub fn fail_replayed() -> SsoError {
  SsoFail(10041017, "单点登录票据已使用")
}

///|
pub fn fail_user_not_found() -> SsoError {
  SsoFail(10041018, "单点登录用户不存在")
}

///|
pub fn fail_user_create() -> SsoError {
  SsoFail(10041019, "单点登录自动创建用户失败")
}

///|
pub fn fail_locked() -> SsoError {
  SsoFail(10041020, "单点登录用户已被锁定")
}

///|
pub fn fail_redirect() -> SsoError {
  SsoFail(10041021, "单点登录跳转地址无效")
}

///|
pub fn fail_key() -> SsoError {
  SsoFail(10041022, "单点登录验签密钥未配置")
}

///|
pub fn sso_internal(msg : String) -> SsoError {
  SsoFail(99999999, msg)
}

///|
pub(all) struct SsoTrustedSystem {
  code : String
  entry_url : String
  identity_field : String
  auto_create : Bool
  default_role_ids : Array[String]
  default_dept_id : String
  default_post_id : String
}

///|
pub fn SsoTrustedSystem::normalized_identity_field(self : SsoTrustedSystem) -> String {
  if self.identity_field == "mobilePhone" { "mobilePhone" } else { "userName" }
}

///|
pub(all) struct SsoConfig {
  mut system_code : String
  mut ticket_ttl_seconds : Int64
  trusted_systems : Array[SsoTrustedSystem]
}

///|
pub fn SsoConfig::find_trusted_system(self : SsoConfig, code : String) -> SsoTrustedSystem? {
  let target = code.trim().to_owned()
  if target.is_empty() {
    return None
  }
  for item in self.trusted_systems {
    if item.code == target {
      return Some(item)
    }
  }
  None
}

///|
pub(all) struct SsoClaims {
  iss : String
  aud : String
  sub : String
  sub_type : String
  jti : String
  iat : Int64
  exp : Int64
  name : String
  mobile_phone : String
}

///|
pub(all) struct SsoTicketResult {
  ticket : String
  url : String
}

///|
pub(all) struct SsoUserInfo {
  user_name : String
  real_name : String
  mobile_phone : String
}

///|
pub(all) struct VerifiedSsoTicket {
  claims : SsoClaims
  replay_key : String
  replay_ttl_seconds : Int64
}

///|
fn trim_owned(s : String) -> String {
  s.trim().to_owned()
}

///|
fn json_to_sso_str(v : Json?) -> String {
  match v {
    Some(String(s)) => trim_owned(s)
    Some(Number(n, ..)) => {
      if n == n.to_int().to_double() {
        n.to_int().to_string()
      } else {
        n.to_string()
      }
    }
    _ => ""
  }
}

///|
fn parse_trusted_system(m : Map[String, Json]) -> SsoTrustedSystem {
  let identity_raw = json_to_sso_str(m.get("identityField"))
  let identity_field = if identity_raw.is_empty() {
    "userName"
  } else {
    identity_raw
  }
  let auto_create = match m.get("autoCreate") {
    Some(True) => true
    Some(False) => false
    Some(String(s)) => s.trim().to_owned().to_lower() != "false"
    _ => true
  }
  let role_ids : Array[String] = []
  match m.get("defaultRoleIds") {
    Some(Array(arr)) =>
      for item in arr {
        let value = json_to_sso_str(Some(item))
        if !value.is_empty() {
          role_ids.push(value)
        }
      }
    _ => ()
  }
  {
    code: json_to_sso_str(m.get("code")),
    entry_url: json_to_sso_str(m.get("entryUrl")),
    identity_field,
    auto_create,
    default_role_ids: role_ids,
    default_dept_id: json_to_sso_str(m.get("defaultDeptId")),
    default_post_id: json_to_sso_str(m.get("defaultPostId")),
  }
}

///|
/// 解析 SSO_CONFIG JSON；空串返回默认配置
pub fn parse_sso_config(raw : String) -> SsoConfig raise SsoError {
  let cfg : SsoConfig = {
    system_code: "",
    ticket_ttl_seconds: DEFAULT_TTL,
    trusted_systems: [],
  }
  if trim_owned(raw).is_empty() {
    return cfg
  }
  let root = @json.parse(raw) catch {
    _ => raise fail_config()
  }
  match root {
    Object(obj) => {
      match obj.get("systemCode") {
        Some(Null) | None => ()
        Some(String(s)) => cfg.system_code = trim_owned(s)
        _ => raise fail_config()
      }
      match obj.get("ticketTtlSeconds") {
        Some(Null) | None => ()
        Some(Number(n, ..)) =>
          if n > 0.0 {
            let ttl = if n < MAX_TTL.to_double() {
              n.to_int64()
            } else {
              MAX_TTL
            }
            if ttl > 0L {
              cfg.ticket_ttl_seconds = ttl
            }
          }
        _ => raise fail_config()
      }
      match obj.get("trustedSystems") {
        Some(Null) | None => ()
        Some(Array(arr)) =>
          for item in arr {
            match item {
              Object(m) => cfg.trusted_systems.push(parse_trusted_system(m))
              _ => raise fail_config()
            }
          }
        _ => raise fail_config()
      }
      cfg
    }
    _ => raise fail_config()
  }
}

///|
/// 对端编码归一化：大写、非字母数字转下划线
pub fn normalize_sso_code(code : String) -> String {
  let upper = trim_owned(code).to_upper()
  let buf = StringBuilder()
  for ch in upper {
    if (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') {
      buf.write_char(ch)
    } else {
      buf.write_char('_')
    }
  }
  buf.to_string()
}

///|
/// 按对端编码取环境变量密钥，缺失回落全局 SSO_VERIFY_KEY
pub fn resolve_sso_verify_key(peer_code : String) -> String {
  let peer = trim_owned(peer_code)
  if !peer.is_empty() {
    let key_name = SSO_VERIFY_KEY_PREFIX + normalize_sso_code(peer)
    match @env.get_env_var(key_name) {
      Some(v) => {
        let key = trim_owned(v)
        if !key.is_empty() {
          return key
        }
      }
      None => ()
    }
  }
  match @env.get_env_var(SSO_VERIFY_KEY) {
    Some(v) => trim_owned(v)
    None => ""
  }
}

///|
/// 仅允许站内相对路径
pub fn validate_sso_redirect(redirect : String) -> String raise SsoError {
  let path = trim_owned(redirect)
  if path.is_empty() {
    return "/"
  }
  let invalid = !path.has_prefix("/") ||
    path.has_prefix("//") ||
    path.contains("\\") ||
    path.contains("\r") ||
    path.contains("\n") ||
    path.has_prefix("/auth/sso") ||
    path.has_prefix("/auth/callback")
  if invalid {
    raise fail_redirect()
  }
  path
}

///|
fn url_query_escape(s : String) -> String {
  let hex = "0123456789ABCDEF"
  let bytes = @utf8.encode(s)
  let buf = StringBuilder()
  for i in 0..<bytes.length() {
    let c = bytes[i].to_int() & 0xFF
    let alnum = (c >= 65 && c <= 90) ||
      (c >= 97 && c <= 122) ||
      (c >= 48 && c <= 57) ||
      c == 45 ||
      c == 95 ||
      c == 46 ||
      c == 126
    if alnum {
      buf.write_char(c.unsafe_to_char())
    } else {
      buf.write_char('%')
      match hex.get_char((c >> 4) & 15) {
        Some(ch) => buf.write_char(ch)
        None => ()
      }
      match hex.get_char(c & 15) {
        Some(ch) => buf.write_char(ch)
        None => ()
      }
    }
  }
  buf.to_string()
}

///|
fn build_redirect_url(entry_url : String, ticket : String, redirect : String) -> String {
  let base = trim_owned(entry_url)
  let sep = if base.has_suffix("?") || base.has_suffix("&") {
    ""
  } else if base.contains("?") {
    "&"
  } else {
    "?"
  }
  base +
  sep +
  "ticket=" +
  url_query_escape(ticket) +
  "&redirect=" +
  url_query_escape(redirect)
}

///|
const B64URL_ALPHABET : String = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

///|
fn b64url_encode(data : Bytes) -> String {
  let buf = StringBuilder()
  let n = data.length()
  let mut i = 0
  while i + 2 < n {
    let v = (data[i].to_int() << 16) |
      (data[i + 1].to_int() << 8) |
      data[i + 2].to_int()
    for k in 0..<4 {
      match B64URL_ALPHABET.get_char((v >> (18 - k * 6)) & 63) {
        Some(c) => buf.write_char(c)
        None => ()
      }
    }
    i = i + 3
  }
  let rest = n - i
  if rest == 1 {
    let v = data[i].to_int() << 16
    for k in 0..<2 {
      match B64URL_ALPHABET.get_char((v >> (18 - k * 6)) & 63) {
        Some(c) => buf.write_char(c)
        None => ()
      }
    }
  } else if rest == 2 {
    let v = (data[i].to_int() << 16) | (data[i + 1].to_int() << 8)
    for k in 0..<3 {
      match B64URL_ALPHABET.get_char((v >> (18 - k * 6)) & 63) {
        Some(c) => buf.write_char(c)
        None => ()
      }
    }
  }
  buf.to_string()
}

///|
fn b64url_char_value(ch : Char) -> Int? {
  let c = ch.to_int()
  if c >= 65 && c <= 90 {
    Some(c - 65)
  } else if c >= 97 && c <= 122 {
    Some(c - 97 + 26)
  } else if c >= 48 && c <= 57 {
    Some(c - 48 + 52)
  } else if c == 45 {
    Some(62)
  } else if c == 95 {
    Some(63)
  } else {
    None
  }
}

///|
fn b64url_decode(s : String) -> Bytes? {
  if s.is_empty() {
    return None
  }
  let chars : Array[Char] = []
  for ch in s {
    chars.push(ch)
  }
  if chars.length() % 4 == 1 {
    return None
  }
  let out : Array[Byte] = []
  let mut acc = 0
  let mut bits = 0
  for ch in chars {
    let v = match b64url_char_value(ch) {
      Some(n) => n
      None => return None
    }
    acc = (acc << 6) | v
    bits = bits + 6
    if bits >= 8 {
      bits = bits - 8
      out.push(((acc >> bits) & 0xFF).to_byte())
    }
  }
  Some(Bytes::from_array(out))
}

///|
fn bytes_eq(a : Bytes, b : Bytes) -> Bool {
  if a.length() != b.length() {
    return false
  }
  let mut diff = 0
  for i in 0..<a.length() {
    diff = diff | (a[i].to_int() ^ b[i].to_int())
  }
  diff == 0
}

///|
fn sha256_hasher() -> &@spec.Hash {
  @sha2.Hasher::new()
}

///|
fn hmac_sha256(key : String, msg : String) -> Bytes {
  @hmac.mac(@utf8.encode(key), @utf8.encode(msg), sha256_hasher)
}

///|
fn new_jti() -> String {
  let rand = @random.Rand()
  let buf = StringBuilder()
  for _ in 0..<32 {
    let n = rand.int(limit=16)
    match "0123456789abcdef".get_char(n) {
      Some(c) => buf.write_char(c)
      None => ()
    }
  }
  buf.to_string()
}

///|
fn sign_ticket(claims : SsoClaims, system_code : String, verify_key : String) -> String {
  let header_map : Map[String, Json] = Map([], capacity=0)
  let _ = header_map.set("alg", Json::string("HS256"))
  let _ = header_map.set("typ", Json::string("JWT"))
  let _ = header_map.set("kid", Json::string(system_code))
  let payload_map : Map[String, Json] = Map([], capacity=0)
  let _ = payload_map.set("iss", Json::string(claims.iss))
  let _ = payload_map.set("aud", Json::string(claims.aud))
  let _ = payload_map.set("sub", Json::string(claims.sub))
  let _ = payload_map.set("subType", Json::string(claims.sub_type))
  let _ = payload_map.set("jti", Json::string(claims.jti))
  let _ = payload_map.set(
    "iat",
    Json::number(claims.iat.to_double(), repr=claims.iat.to_string()),
  )
  let _ = payload_map.set(
    "exp",
    Json::number(claims.exp.to_double(), repr=claims.exp.to_string()),
  )
  if !claims.name.is_empty() {
    let _ = payload_map.set("name", Json::string(claims.name))
  }
  if !claims.mobile_phone.is_empty() {
    let _ = payload_map.set("mobilePhone", Json::string(claims.mobile_phone))
  }
  let header_part = b64url_encode(@utf8.encode(Json::object(header_map).stringify()))
  let payload_part = b64url_encode(@utf8.encode(Json::object(payload_map).stringify()))
  let signing_input = header_part + "." + payload_part
  let sig = b64url_encode(hmac_sha256(verify_key, signing_input))
  signing_input + "." + sig
}

///|
fn verify_signature(signing_input : String, sig_part : String, verify_key : String) -> Bool {
  let actual = match b64url_decode(sig_part) {
    Some(v) => v
    None => return false
  }
  // 重编码逐字比对，拒绝仅改 base64url 末尾 padding 位的伪签名
  if b64url_encode(actual) != sig_part {
    return false
  }
  let expected = hmac_sha256(verify_key, signing_input)
  bytes_eq(expected, actual)
}

///|
/// 签发一次性 SSO 票据与跳转地址
pub fn issue_sso_ticket(
  enabled : Bool,
  cfg : SsoConfig,
  login_user : SsoUserInfo,
  target_code : String,
  redirect : String,
) -> SsoTicketResult raise SsoError {
  if !enabled {
    raise fail_disabled()
  }
  if cfg.system_code.is_empty() {
    raise fail_config()
  }
  let target = trim_owned(target_code)
  if target.is_empty() || target == cfg.system_code {
    raise fail_target()
  }
  let trusted = match cfg.find_trusted_system(target) {
    Some(t) => t
    None => raise fail_target()
  }
  if trusted.entry_url.is_empty() {
    raise fail_target()
  }
  let identity_field = trusted.normalized_identity_field()
  let sub = if identity_field == "mobilePhone" {
    trim_owned(login_user.mobile_phone)
  } else {
    trim_owned(login_user.user_name)
  }
  if sub.is_empty() {
    raise fail_ticket()
  }
  let safe_redirect = validate_sso_redirect(redirect)
  let verify_key = resolve_sso_verify_key(target)
  if verify_key.is_empty() {
    raise fail_key()
  }
  let now = epoch_secs()
  let ttl = if cfg.ticket_ttl_seconds <= 0L {
    DEFAULT_TTL
  } else {
    cfg.ticket_ttl_seconds
  }
  let claims : SsoClaims = {
    iss: cfg.system_code,
    aud: target,
    sub,
    sub_type: identity_field,
    jti: new_jti(),
    iat: now,
    exp: now + ttl,
    name: trim_owned(login_user.real_name),
    mobile_phone: trim_owned(login_user.mobile_phone),
  }
  let ticket = sign_ticket(claims, cfg.system_code, verify_key)
  {
    ticket,
    url: build_redirect_url(trusted.entry_url, ticket, safe_redirect),
  }
}

///|
fn dot_parts(text : String) -> Array[String] {
  let out : Array[String] = []
  let mut buf : Array[Char] = []
  for ch in text {
    if ch == '.' {
      out.push(String::from_array(buf))
      buf = []
    } else {
      buf.push(ch)
    }
  }
  out.push(String::from_array(buf))
  out
}

///|
fn claim_int64(v : Json?) -> Int64? {
  match v {
    Some(Number(n, ..)) =>
      if n >= -9.22e18 && n <= 9.22e18 {
        Some(n.to_int64())
      } else {
        None
      }
    _ => None
  }
}

///|
/// 验签并校验票据（不消费重放键；返回键与 TTL 供调用方 Redis SET NX EX 消费）
pub fn verify_sso_ticket(
  cfg : SsoConfig,
  ticket : String,
  now : Int64,
) -> VerifiedSsoTicket raise SsoError {
  if cfg.system_code.is_empty() {
    raise fail_config()
  }
  let raw = trim_owned(ticket)
  if raw.is_empty() {
    raise fail_ticket()
  }
  let parts = dot_parts(raw)
  if parts.length() != 3 ||
    parts[0].is_empty() ||
    parts[1].is_empty() ||
    parts[2].is_empty() {
    raise fail_ticket()
  }
  let header_raw = match b64url_decode(parts[0]) {
    Some(v) => v
    None => raise fail_ticket()
  }
  let payload_raw = match b64url_decode(parts[1]) {
    Some(v) => v
    None => raise fail_ticket()
  }
  let header_json = @json.parse(@utf8.decode_lossy(header_raw[:])) catch {
    _ => raise fail_ticket()
  }
  let payload_json = @json.parse(@utf8.decode_lossy(payload_raw[:])) catch {
    _ => raise fail_ticket()
  }
  let header = match header_json {
    Object(m) => m
    _ => raise fail_ticket()
  }
  let payload = match payload_json {
    Object(m) => m
    _ => raise fail_ticket()
  }
  let alg = match header.get("alg") {
    Some(String(s)) => s
    _ => ""
  }
  if alg != "HS256" {
    raise fail_ticket()
  }
  let iss = json_to_sso_str(payload.get("iss"))
  if iss.is_empty() {
    raise fail_ticket()
  }
  let trusted = match cfg.find_trusted_system(iss) {
    Some(t) => t
    None => raise fail_ticket()
  }
  let verify_key = resolve_sso_verify_key(iss)
  if verify_key.is_empty() {
    raise fail_key()
  }
  if !verify_signature(parts[0] + "." + parts[1], parts[2], verify_key) {
    raise fail_ticket()
  }
  let aud = json_to_sso_str(payload.get("aud"))
  if cfg.system_code != aud {
    raise fail_ticket()
  }
  let sub = json_to_sso_str(payload.get("sub"))
  let sub_type = json_to_sso_str(payload.get("subType"))
  let jti = json_to_sso_str(payload.get("jti"))
  if sub.is_empty() || sub_type.is_empty() || jti.is_empty() {
    raise fail_ticket()
  }
  if trusted.normalized_identity_field() != sub_type {
    raise fail_ticket()
  }
  let iat = match claim_int64(payload.get("iat")) {
    Some(v) => v
    None => raise fail_ticket()
  }
  let exp = match claim_int64(payload.get("exp")) {
    Some(v) => v
    None => raise fail_ticket()
  }
  if exp <= iat {
    raise fail_ticket()
  }
  if now > exp + CLOCK_SKEW {
    raise fail_expired()
  }
  if iat > now + CLOCK_SKEW {
    raise fail_ticket()
  }
  let replay_key = REPLAY_PREFIX + iss + ":" + jti
  let gap = exp - now
  let base_ttl = if gap < 1L { 1L } else { gap }
  let claims : SsoClaims = {
    iss,
    aud,
    sub,
    sub_type,
    jti,
    iat,
    exp,
    name: json_to_sso_str(payload.get("name")),
    mobile_phone: json_to_sso_str(payload.get("mobilePhone")),
  }
  {
    claims,
    replay_key,
    replay_ttl_seconds: base_ttl + REPLAY_BUFFER,
  }
}
