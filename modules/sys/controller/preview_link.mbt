// 外部预览（kkFileView）签名直链 —— 纯计算件，判据落 preview_link_wbtest.mbt
// 〔框架 issue 2026-12-05 案卷 §3.2，与 fastapi/goframe/gin/hertz/nestjs/salvo/laravel 同形〕
//
// token = {fileInfoId}.{exp}.{base64url(HMAC-SHA256("fileInfoId|exp"))}，三段点分；
// fileId 段禁空禁点（带点会被取流侧认成另一条文件）。
// 配置三码（env 同名优先，其次 sys_config，任一为空＝功能关闭）：
// PREVIEW_SERVICE_URL / PUBLIC_BASE_URL / PREVIEW_LINK_SECRET。

///|
/// 校验失败的两档：过期（取流端 410）与不合法（取流端 403）。不并进 MldongError——
/// 那条链是"HTTP 恒 200 + body code"，取流端要的正是真实状态码。
priv suberror PreviewError {
  Expired
  Invalid
}

///|
/// 签名有效期（秒），与其余栈同值
const LINK_TTL : Int64 = 300L

///|
/// 标准字母表 base64（含 '='）→ url-safe 且去 padding：token 按点分三段，
/// '='/'+'/'/' 混进去会让分段与传输都变脏。
/// ⚠ 必须 `replace_all`——本工具链的 `replace` 只换**第一处**（签出的 token 里
/// 第二个 '+' 会原样留下，与 python/java 侧算出的签名对不上；wbtest 的跨语言锚点盯这条）
fn url_b64(data : Bytes) -> String {
  base64_of(data)
    .replace_all(old="+", new="-")
    .replace_all(old="/", new="_")
    .replace_all(old="=", new="")
}

///|
/// sha2 工厂：`mac` 只吃 `() -> &@spec.Hash`，返回具体类型的闭包不会协变成它，得显式标出口
fn sha256_hasher() -> &@spec.Hash {
  @sha2.Hasher::new()
}

///|
/// HMAC-SHA256 → url-safe base64（mooncrypt 的 sha2 默认档就是 Sha256）
fn hmac_b64url(secret : String, payload : String) -> String {
  url_b64(@hmac.mac(@utf8.encode(secret), @utf8.encode(payload), sha256_hasher))
}

///|
/// 定长异或比较：MoonBit 没有 compare_digest 出口，签名段等长才逐字节比，
/// 短路只泄露长度（长度本身是公开值）
fn const_eq(a : String, b : String) -> Bool {
  let ab = @utf8.encode(a)
  let bb = @utf8.encode(b)
  if ab.length() != bb.length() {
    return false
  }
  let mut diff = 0
  for i in 0..<ab.length() {
    diff = diff | (ab[i].to_int() ^ bb[i].to_int())
  }
  diff == 0
}

///|
/// fileId 段形状：非空且不含点
fn preview_id_ok(id : String) -> Bool {
  !id.is_empty() && !id.contains(".")
}

///|
/// 按 '.' 切段：本工具链 String.split 返回 Iter，而这里要的是"段数 + 下标"，
/// 手写一遍比 collect 再转 String 更直白（token 是 ASCII，无性能负担）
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
/// 签发 token（形状不合法的 id 直接 None，不产出"用坏 id 也能签出可用 token"）
fn sign_token(id : String, exp : Int64, secret : String) -> String? {
  if !preview_id_ok(id) {
    None
  } else {
    Some(id + "." + exp.to_string() + "." + hmac_b64url(secret, id + "|" + exp.to_string()))
  }
}

///|
/// 校验签名并取回 fileInfoId。判序与参考实现一致：形状 → 过期 → 签名 → fileId 段。
/// exp 段只收十进制：空串/带符号会被折成别的数值，把「..」这类畸形判成"已过期"回 410，
/// 而契约要的是 403。
fn verify_token(token : String, secret : String, now : Int64) -> String raise PreviewError {
  let parts = dot_parts(token)
  if parts.length() != 3 {
    raise Invalid
  }
  let fid = parts[0]
  let exp_text = parts[1]
  let sig = parts[2]
  if exp_text.is_empty() || !exp_text.all(c => c >= '0' && c <= '9') {
    raise Invalid
  }
  let exp = @string.parse_int64(exp_text) catch {
    _ => raise Invalid
  }
  if exp < now {
    raise Expired
  }
  if !const_eq(hmac_b64url(secret, fid + "|" + exp.to_string()), sig) {
    raise Invalid
  }
  if !preview_id_ok(fid) {
    raise Invalid
  }
  fid
}

///|
/// 路径尾段（'/' 或 '\' 分隔）：original_filename 理论上是纯文件名，但它是上传方给的串，
/// 拼进直链前兜住带路径的输入
fn tail_segment(text : String) -> String {
  let mut last = ""
  let mut buf : Array[Char] = []
  for ch in text {
    if ch == '/' || ch == '\\' {
      last = String::from_array(buf)
      buf = []
    } else {
      buf.push(ch)
    }
  }
  let tail = String::from_array(buf)
  if tail.is_empty() { last } else { tail }
}

///|
/// kkFileView 4.1 靠 URL 末段后缀判类型，无后缀直接 500 ⇒ 展示名缺后缀时补回 ext
fn preview_link_filename(filename : String, ext : String) -> String {
  let base = tail_segment(filename).trim().to_owned()
  let name = if base.is_empty() { "file" } else { base }
  let suffix = ext.trim_start(chars=".").to_owned().to_lower()
  if suffix.is_empty() || name.to_lower().has_suffix("." + suffix) {
    name
  } else {
    name + "." + suffix
  }
}

///|
/// 去掉尾部斜杠（拼接用，免得直链出 double slash）
fn trim_slashes(text : String) -> String {
  let mut out = text
  while out.has_suffix("/") && out.length() > 0 {
    out = out[:out.length() - 1].to_owned()
  }
  out
}

///|
/// 我方签名直链（预览服务凭它回源取流，token 就是凭证）
fn preview_public_link(
  base : String,
  secret : String,
  id : String,
  filename : String,
  ext : String,
  now : Int64,
) -> String? {
  let token = match sign_token(id, now + LINK_TTL, secret) {
    Some(t) => t
    None => return None
  }
  let name = preview_link_filename(filename, ext)
  Some(trim_slashes(base) + "/sys/fileInfo/preview/" + token + "/" + percent_encode(name))
}

///|
/// kkFileView 在线预览地址；未配置服务/密钥时 None（前端据此回落内置预览提示）。
/// url= 参数用标准 base64（含 '='）再百分号编码——与 fastapi 参考实现同一写法，
/// 预览服务侧只认这一种。
fn preview_external_url(
  service : String,
  base : String,
  secret : String,
  id : String,
  filename : String,
  ext : String,
  now : Int64,
) -> String? {
  // 三件任一为空＝功能关闭（回 None，不是错误）。base 也算：空 base 出来的直链是相对地址，
  // 预览服务回访不到文件，比"没有外部预览入口"更坏——控制器那边已用请求 Host 兜一层
  if service.is_empty() || secret.is_empty() || base.is_empty() {
    return None
  }
  let direct = match preview_public_link(base, secret, id, filename, ext, now) {
    Some(d) => d
    None => return None
  }
  Some(
    trim_slashes(service) + "/onlinePreview?url=" + percent_encode(base64_of(@utf8.encode(direct))),
  )
}
