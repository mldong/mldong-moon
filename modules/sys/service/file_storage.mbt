// 文件存储端口 —— boot2 x-file-storage / fastapi `FileStorage(ABC)` 的 moon 同位。
// 分工：**对象怎么放**是存储后端的事，**台账怎么写**是 service 的事，两边只在 StoredObject 上握手。
// 首版只有 LocalStorage（本地盘直写，沿用 upload_file 既有的 `{base}/yyyyMM/{objectId}.ext` 布局）；
// 将来接 MinIO/S3＝再实现一遍本端口（`initiate_multipart` 返回平台真实会话号、
// `merge_parts` 换成 ListParts 拉 etag + CompleteMultipartUpload），service 与控制器零改动。
//
// ⚠ `@fs` 全套（mkdir/write_file/read_file/open/create/File.*/remove/rmdir/exists）抛的是**开放 Error**，
// 在本端口的 `raise @core.MldongError` 签名下必须逐个就地转档（见文末 fs_* 薄封装）；
// `remove`/`rmdir` 走吞错档（清理动作要幂等）。exists 干脆不用——预判一次等于多一次可失败的 IO。

///|
/// 对象位置：磁盘路径与对外 url 一次算全（契约 UC-0604 明写
/// "url 在初始化时即可计算并写入记录"——本地盘有确定性地址，分片还没合并也先落台账）。
pub(all) struct StoredObject {
  /// 文件所属对象 id（boot2 IdWorker objectId 同位）
  object_id : String
  /// 扩展名（无扩展名为空串）
  ext : String
  /// 存储文件名：object_id[.ext]
  filename : String
  /// 磁盘目录（落 sys_file_info.base_path）
  base_path : String
  /// 相对路径 /yyyyMM/filename（落 sys_file_info.path）
  path : String
  /// 对外访问地址 /uploadfiles/yyyyMM/filename（落 sys_file_info.url）
  url : String
}

///|
/// 客户端直传凭证（契约 2026-12-20 直传立案 §3.1 六键；fileInfoId/objectKey 由 service 拼全八键）。
/// uploadHeaders/uploadFields 空表必须序列化成 `{}` 而不是 null；
/// **不得携带 AK/SK 或 Authorization**（那是可复用的全局密钥，不是限对象限 TTL 的凭证）。
pub(all) struct DirectUploadCredential {
  /// 上传方法：PUT 或 POST（v1 S3 兼容实现默认 PUT）
  upload_method : String
  /// 客户端可达的直传地址（含签名）
  upload_url : String
  /// 直传需携带的请求头（至少 Content-Type）
  upload_headers : Map[String, String]
  /// POST 表单字段（PUT 恒为空表）
  upload_fields : Map[String, String]
  /// POST 表单的文件字段名
  file_field_name : String
  /// 凭证有效期（秒）
  expires_in : Int
}

///|
/// 直传凭证默认有效期（秒，契约 2026-12-20 §3.1 默认 TTL 900；后端返回 <=0 时 service 回落本值）
pub const DIRECT_UPLOAD_DEFAULT_EXPIRES : Int = 900

///|
/// 存储后端端口。`is_support_multipart`/`plan_object` 是纯计算，其余异步（云后端要发网络请求）。
pub(open) trait FileStorage {
  /// 平台名（落 sys_file_info.platform：local / minio / s3 …）
  fn platform_name(Self) -> String
  /// 是否支持手动分片（boot2 `isSupportMultipart()` 同位；不支持时 initiate 直接业务失败）
  fn is_support_multipart(Self) -> Bool
  /// 规划对象位置（不碰存储；object id 自生成）
  fn plan_object(Self, original_filename : String, ym : String) -> StoredObject
  /// 规划**指定对象 id** 的位置（直传用：fileInfoId 即对象 id，key 形状 {yyyyMM}/{fileInfoId}.{ext}）
  fn plan_object_with_id(
    Self,
    object_id : String,
    original_filename : String,
    ym : String,
  ) -> StoredObject
  /// 整对象写入（普通上传）
  async fn put_object(Self, object : StoredObject, content : Bytes) -> Unit raise @core.MldongError
  /// 按区间读回对象（受控下载用，2026-12-04 案卷 §4）：调用方从 0 起循环取，
  /// **取到短块（少于 length）即结束**——整对象读进内存正是这条通道要避免的事。
  /// object_key 来自接口直传参数，实现方必须做归属校验，越界/不存在一律
  /// raise InvalidParam("文件不存在")，不外泄存储路径。
  /// s3/minio 后端＝GetObject 带 Range 头，形状天然一致。
  async fn read_object(
    Self,
    object_key : String,
    offset : Int64,
    length : Int,
  ) -> Bytes raise @core.MldongError
  /// 删对象（清理用；不存在即静默）
  async fn remove_object(Self, object : StoredObject) -> Unit raise @core.MldongError
  /// 开启分片会话并返回 uploadId（本地＝自生成；s3＝CreateMultipartUpload 的会话号）
  async fn initiate_multipart(Self, object : StoredObject) -> String raise @core.MldongError
  /// 落一枚分片（序号从 1 起；同序号重复到达＝覆盖，不追加出两份）。
  /// object 是会话归属的对象坐标：local 用不上，s3 的 UploadPart 必须拿 key 拼请求
  async fn put_part(
    Self,
    upload_id : String,
    object : StoredObject,
    part_number : Int,
    content : Bytes,
  ) -> Unit raise @core.MldongError
  /// 按调用方给的序号顺序把分片拼成最终对象，返回**合并后的真实字节数**。
  /// 序号列表由台账决定（契约 UC-0605"分片按序号规范命名落盘，服务端排序合并"）——
  /// 既不按到达序（fastapi 本地版那样），也不靠文件名猜。
  async fn merge_parts(
    Self,
    upload_id : String,
    object : StoredObject,
    part_numbers : Array[Int],
  ) -> Int64 raise @core.MldongError
  /// 清掉该会话的暂存残留（取消分片、或合并成功后收尾；不存在即静默）。
  /// object 同上：s3 的 AbortMultipartUpload 需要对象 key 定位会话
  async fn discard_parts(Self, upload_id : String, object : StoredObject) -> Unit raise @core.MldongError
  /// 对象对外访问地址（key → url；直传 complete 回填用）
  fn object_url(Self, object_key : String) -> String
  /// 生成客户端直传凭证（2026-12-20 直传立案 §3.1/§3.5）：local 等不支持直传的后端
  /// 一律 raise 统一业务失败「当前存储平台不支持直传」；响应不得携带 AK/SK
  async fn presign_upload(
    Self,
    object_key : String,
    content_type : String,
    expires_seconds : Int,
  ) -> DirectUploadCredential raise @core.MldongError
  /// 对象实际字节数（直传 complete 的存在与大小校验用）；不存在/越界一律返回 None
  /// （service 译成「直传文件不存在」——Option 比专设错误类型少一层转档，端口无第二错误面）
  async fn stat_object(Self, object_key : String) -> Int64? raise @core.MldongError
}

///|
/// 本地盘实现。root＝`upload_base_path()`（env MLDONG_UPLOAD_PATH 缺省 ./uploadfiles），
/// url 前缀固定 `/uploadfiles`（与既有 upload 出口一致）。
pub(all) struct LocalStorage {
  root : String
  url_prefix : String
}

///|
pub fn LocalStorage::make(root : String) -> LocalStorage {
  { root, url_prefix: "/uploadfiles" }
}

///|
fn multipart_dir(root : String, upload_id : String) -> String {
  // 点开头目录＝不属于任何对外对象：本模块的读侧闸只管越根，挡它的是静态面的键闸
  // （controller/static_files.mbt `static_object_key` 拒点开头段）
  root + "/.multipart/" + upload_id
}

///|
/// 对象键 → root 之内的本地盘路径（受控下载用）。
/// 键是接口直传参数，`..` 段能爬到 root 之外，把"仅登录态"的端点变成任意文件读
/// ⇒ 逐段判：出现 `..` 直接当"不存在"，不做解析式拼接；反斜杠按分隔符同判
/// （native Windows 上 @fs 认它），`.` 段与首斜杠天然被空段过滤吃掉。
/// 与 goframe LocalPath、gin/hertz LocalPath、fastapi _local_path、nestjs localPath 同形。
fn local_object_path(root : String, object_key : String) -> String raise @core.MldongError {
  let parts : Array[String] = []
  let mut buf : Array[Char] = []
  for ch in object_key {
    if ch == '/' || ch == '\\' {
      if !buf.is_empty() {
        parts.push(String::from_array(buf))
        buf = []
      }
    } else {
      buf.push(ch)
    }
  }
  if !buf.is_empty() {
    parts.push(String::from_array(buf))
  }
  let mut out = root
  for p in parts {
    if p == "." {
      continue
    }
    if p == ".." {
      raise @core.MldongError::InvalidParam("文件不存在")
    }
    out = out + "/" + p
  }
  out
}

///|
/// 分片文件名 part_00001：序号补零到 5 位（与 fastapi/boot2 的本地命名同形，
/// 排障时人眼能直接对上序号；合并顺序仍由台账给的序号列表决定）
fn part_name(part_number : Int) -> String {
  let text = part_number.to_string()
  let pad = 5 - text.length()
  let mut i = 0
  let mut zeros = ""
  while i < pad {
    zeros = zeros + "0"
    i = i + 1
  }
  "part_" + zeros + text
}

///|
pub impl FileStorage for LocalStorage with fn platform_name(self) -> String {
  let _ = self
  "local"
}

///|
pub impl FileStorage for LocalStorage with fn is_support_multipart(self) -> Bool {
  let _ = self
  true
}

///|
pub impl FileStorage for LocalStorage with fn plan_object(self, original_filename, ym) {
  self.plan_object_with_id(@core.next_id().to_string(), original_filename, ym)
}

///|
/// 直传的规划入口：object id 由调用方（service 用 fileInfoId）给定，
/// key 形状 {yyyyMM}/{fileInfoId}.{ext} 与既有 upload/分片同规则
pub impl FileStorage for LocalStorage with fn plan_object_with_id(self, object_id, original_filename, ym) {
  let ext = filename_ext(original_filename)
  let stored = object_id + (if ext.is_empty() { "" } else { "." + ext })
  {
    object_id,
    ext,
    filename: stored,
    base_path: self.root + "/" + ym,
    path: "/" + ym + "/" + stored,
    url: self.url_prefix + "/" + ym + "/" + stored,
  }
}

///|
pub impl FileStorage for LocalStorage with fn put_object(self, object, content) {
  let _ = self
  fs_mkdir(object.base_path)
  fs_write(object.base_path + "/" + object.filename, content, append=false)
}

///|
pub impl FileStorage for LocalStorage with fn remove_object(self, object) {
  let _ = self
  fs_drop_if_exists(object.base_path + "/" + object.filename)
}

///|
/// 分块读对象：先按 size 夹住请求长度（越过 EOF 回空块＝读结束信号），
/// 打不开/非常规文件/读不动一律归一成「文件不存在」——存储路径与底层错误串不外泄给客户端。
pub impl FileStorage for LocalStorage with fn read_object(self, object_key, offset, length) {
  let path = local_object_path(self.root, object_key)
  let file = try {
    @fs.open(path, mode=ReadOnly)
  } catch {
    _ => raise @core.MldongError::InvalidParam("文件不存在")
  }
  // 目录得在这儿判：posix/wasm 档 `open(dir, ReadOnly)` 不报错且 size 给 0，
  // 只靠下面 size 失败兜不住——不判 kind 就会把目录读成"零字节文件"回 200 空体
  // （静态直链要求目录 404，案卷 2026-12-21 §4.2 MoonBit 行）
  match file.kind() {
    @fs.Regular => ()
    _ => {
      let _ = file.close()
      raise @core.MldongError::InvalidParam("文件不存在")
    }
  }
  let size = file.size() catch {
    _ => {
      let _ = file.close()
      // 目录、权限、半态文件都落这里：@fs 的错误串带绝对路径，不能进 msg
      // （goframe/nestjs/laravel 同策＝一律归一成「文件不存在」）
      raise @core.MldongError::InvalidParam("文件不存在")
    }
  }
  let remain = size - offset
  if remain <= 0L {
    let _ = file.close()
    b""
  } else {
    let want = if length.to_int64() < remain { length } else { remain.to_int() }
    let data = file.read_exactly_at(want, position=offset) catch {
      _ => {
        let _ = file.close()
        raise @core.MldongError::InvalidParam("文件不存在")
      }
    }
    let _ = file.close()
    data
  }
}

///|
/// 本地会话号＝雪花 id（契约 UC-0604：local 自生成）。object 不消费，留着让端口形状
/// 与云后端一致（s3 的 CreateMultipartUpload 要以对象 key 发起）。
pub impl FileStorage for LocalStorage with fn initiate_multipart(self, _object) -> String {
  let upload_id = @core.next_id().to_string()
  fs_mkdir(multipart_dir(self.root, upload_id))
  upload_id
}

///|
pub impl FileStorage for LocalStorage with fn put_part(self, upload_id, object, part_number, content) {
  // object 本地用不上（分片目录按 upload_id 定位），留着与 s3 后端同形
  let _ = object
  let dir = multipart_dir(self.root, upload_id)
  fs_mkdir(dir)
  // append=false ⇒ CreateOrTruncate，同序号重写天然是覆盖；
  // 若走 append 会把后写的短分片接在旧字节后面，拼出脏文件
  fs_write(dir + "/" + part_name(part_number), content, append=false)
}

///|
pub impl FileStorage for LocalStorage with fn merge_parts(self, upload_id, object, part_numbers) {
  let dir = multipart_dir(self.root, upload_id)
  fs_mkdir(object.base_path)
  // 逐片定位写入（create 默认 CreateOrTruncate ⇒ 重复合并同一会话不留半态），
  // 不把整个对象读进内存——分片上传的动机就是大文件
  let out = fs_create(object.base_path + "/" + object.filename)
  let mut total = 0L
  for n in part_numbers {
    let src = fs_open_read(dir + "/" + part_name(n), n)
    let size = src.size() catch {
      e => {
        src.close()
        raise @core.MldongError::InvalidParam("分片 \{n} 不可读: \{e}")
      }
    }
    let data = src.read_exactly_at(size.to_int(), position=0L) catch {
      e => {
        src.close()
        raise @core.MldongError::InvalidParam("分片 \{n} 读取失败: \{e}")
      }
    }
    let _ = src.close()
    let _ = out.write_at(data, position=total) catch {
      e => raise @core.MldongError::Internal("merge write 分片 \{n}: \{e}")
    }
    total = total + size
  }
  let _ = out.sync(only_data=true) catch {
    e => raise @core.MldongError::Internal("merge sync: \{e}")
  }
  let _ = out.close()
  total
}

///|
pub impl FileStorage for LocalStorage with fn discard_parts(self, upload_id, object) {
  // 同上：object 本地用不上，留着与 s3 后端同形
  let _ = object
  // 幂等清理：目录已被合并清掉/从未建起都算成功
  fs_rmtree_if_exists(multipart_dir(self.root, upload_id))
}

///|
/// 对象对外访问地址：{url_prefix}/{key}（首斜杠剥掉——key 按本栈形状不带头，但直传/回查面可能带）
pub impl FileStorage for LocalStorage with fn object_url(self, object_key) {
  let key = if object_key.has_prefix("/") { object_key[1:].to_owned() } else { object_key }
  self.url_prefix + "/" + key
}

///|
/// 本地盘没有"客户端直传对象存储"语义，统一业务失败「当前存储平台不支持直传」
/// （契约 2026-12-20 §3.5：local 不伪造直传，也不预先生成凭证）
pub impl FileStorage for LocalStorage with fn presign_upload(self, _object_key, _content_type, _expires_seconds) {
  let _ = self
  raise @core.MldongError::InvalidParam("当前存储平台不支持直传")
}

///|
/// 本地 stat：路径越界（`..` 段）/文件不存在/目录一律 None（与读侧 local_object_path 同族闸，
/// 对外不吐存储路径；service 译成「直传文件不存在」）
pub impl FileStorage for LocalStorage with fn stat_object(self, object_key) {
  let path = local_object_path(self.root, object_key) catch {
    _ => return None
  }
  let file = @fs.open(path, mode=ReadOnly) catch {
    _ => return None
  }
  let size = file.size() catch {
    e => {
      let _ = file.close()
      ignore(e)
      return None
    }
  }
  let _ = file.close()
  Some(size)
}

///|
pub extend LocalStorage with FileStorage::{
  is_support_multipart,
  plan_object,
  plan_object_with_id,
  put_object,
  read_object,
  remove_object,
  initiate_multipart,
  put_part,
  merge_parts,
  discard_parts,
  object_url,
  presign_upload,
  stat_object,
}

///|
/// `@fs.exists` 转档：ENOENT 已由 @fs.exists 自己折成 false，剩下的都是真故障
async fn fs_exists(path : String) -> Bool raise @core.MldongError {
  try {
    @fs.exists(path)
  } catch {
    e => raise @core.MldongError::Internal("exists \{path}: \{e}")
  }
}

///|
/// 先探再删：目录/文件已不在就当成功，真删失败才外抛（端口侧要档位，云后端会真抛）
async fn fs_drop_if_exists(path : String) -> Unit raise @core.MldongError {
  if fs_exists(path) {
    try {
      @fs.remove(path)
    } catch {
      e => raise @core.MldongError::Internal("remove \{path}: \{e}")
    }
  }
}

///|
async fn fs_rmtree_if_exists(path : String) -> Unit raise @core.MldongError {
  if fs_exists(path) {
    try {
      @fs.rmdir(path, recursive=true)
    } catch {
      e => raise @core.MldongError::Internal("rmdir \{path}: \{e}")
    }
  }
}

// ── @fs 薄封装：开放 Error → MldongError 的转档只在这一处发生；清理类走吞错档 ──

///|
async fn fs_mkdir(path : String) -> Unit raise @core.MldongError {
  try {
    @fs.mkdir(path, recursive=true, allow_exist=true)
  } catch {
    e => raise @core.MldongError::Internal("mkdir \{path}: \{e}")
  }
}

///|
async fn fs_write(path : String, content : Bytes, append? : Bool = false) -> Unit raise @core.MldongError {
  try {
    @fs.write_file(path, content, append=append)
  } catch {
    e => raise @core.MldongError::Internal("write \{path}: \{e}")
  }
}

///|
async fn fs_create(path : String) -> @fs.File raise @core.MldongError {
  try {
    @fs.create(path)
  } catch {
    e => raise @core.MldongError::Internal("create \{path}: \{e}")
  }
}

///|
/// 分片读不开＝"该序号没传上来"，属业务失败（boot2/fastapi 同档：合并前置不满足）
async fn fs_open_read(path : String, part_number : Int) -> @fs.File raise @core.MldongError {
  try {
    @fs.open(path, mode=ReadOnly)
  } catch {
    e => raise @core.MldongError::InvalidParam("分片 \{part_number} 缺失或不可读: \{e}")
  }
}
