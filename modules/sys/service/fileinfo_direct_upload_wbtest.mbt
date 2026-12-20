// 直传三端点的白盒尺子（契约 2026-12-20 直传立案 §3/§5 local-only 验收面）：
// 不碰 HTTP，只钉「服务层会话判定 ↔ 存储端口」这一层——假 DAO/假存储喂进 FileInfoServiceImpl，
// 与 GoFrame logic/file_info_direct_upload_test.go 同套场景：
//   initiate：local 统一失败且不落行 / 正向行形状 / 凭证原料；
//   complete：stat 校验、幂等、对象不存在、大小不一致、非会话/跨用户统一失败；
//   abort：pending 清行清对象、completed 拒绝、非会话/跨用户统一失败；
//   回归：既有 upload/分片/下载全链不受影响。

///|
/// 假 DAO：内存 Map + 调用台账（只记发生，不记全量快照）
priv struct FakeFileInfoDao {
  rows : Map[Int64, @entity.FileInfo]
  inserted : Array[Int64]
  updated : Array[Int64]
  deleted : Array[Int64]
}

///|
impl @dao.FileInfoDao for FakeFileInfoDao with fn insert(self, d) {
  self.rows[d.id] = d
  self.inserted.push(d.id)
  d.id
}

///|
impl @dao.FileInfoDao for FakeFileInfoDao with fn update(self, d) {
  self.rows[d.id] = d
  self.updated.push(d.id)
}

///|
impl @dao.FileInfoDao for FakeFileInfoDao with fn remove_by_ids(self, ids) {
  for id in ids {
    self.rows.remove(id)
    self.deleted.push(id)
  }
}

///|
impl @dao.FileInfoDao for FakeFileInfoDao with fn find_by_id(self, id) {
  self.rows.get(id)
}

///|
impl @dao.FileInfoDao for FakeFileInfoDao with fn find_by_ids(self, ids) {
  let out : Array[@entity.FileInfo] = []
  for id in ids {
    match self.rows.get(id) {
      Some(d) => out.push(d)
      None => ()
    }
  }
  out
}

///|
impl @dao.FileInfoDao for FakeFileInfoDao with fn page(self, _w, _page_num, _page_size) {
  let list : Array[@entity.FileInfo] = self.rows.values().collect()
  let n = list.length()
  (n, list)
}

///|

///|
/// 假存储：presign/stat 走内存档（模拟对象存储后端），object_url 与 GoFrame 假件同形；
/// 其余方法只记调用不落盘
priv struct FakeDirectStorage {
  presign_calls : Array[(String, String, Int)]
  stat_calls : Array[String]
  stat_sizes : Map[String, Int64]
  removed : Array[String]
}

///|
impl FileStorage for FakeDirectStorage with fn platform_name(self) -> String {
  let _ = self
  "minio"
}

///|
impl FileStorage for FakeDirectStorage with fn is_support_multipart(self) -> Bool {
  let _ = self
  true
}

///|
impl FileStorage for FakeDirectStorage with fn plan_object(self, original_filename, ym) {
  self.plan_object_with_id(@core.next_id().to_string(), original_filename, ym)
}

///|
impl FileStorage for FakeDirectStorage with fn plan_object_with_id(self, object_id, original_filename, ym) {
  let ext = filename_ext(original_filename)
  let stored = object_id + (if ext.is_empty() { "" } else { "." + ext })
  {
    object_id,
    ext,
    filename: stored,
    base_path: "wb-root/" + ym,
    path: "/" + ym + "/" + stored,
    url: self.object_url(ym + "/" + stored),
  }
}

///|
impl FileStorage for FakeDirectStorage with fn put_object(self, _object, _content) {
  let _ = self
  ()
}

///|
impl FileStorage for FakeDirectStorage with fn read_object(self, _object_key, _offset, _length) {
  let _ = self
  b""
}

///|
impl FileStorage for FakeDirectStorage with fn remove_object(self, object) {
  self.removed.push(object.base_path + "/" + object.filename)
}

///|
impl FileStorage for FakeDirectStorage with fn initiate_multipart(self, _object) -> String {
  let _ = self
  "wb-upload-1"
}

///|
impl FileStorage for FakeDirectStorage with fn put_part(self, _upload_id, _object, _part_number, _content) {
  let _ = self
  ()
}

///|
impl FileStorage for FakeDirectStorage with fn merge_parts(self, _upload_id, _object, _part_numbers) {
  let _ = self
  7L
}

///|
impl FileStorage for FakeDirectStorage with fn discard_parts(self, _upload_id, _object) {
  let _ = self
  ()
}

///|
impl FileStorage for FakeDirectStorage with fn object_url(self, object_key) {
  let _ = self
  let key = if object_key.has_prefix("/") { object_key[1:].to_owned() } else { object_key }
  "https://storage.example.com/bucket/" + key
}

///|
impl FileStorage for FakeDirectStorage with fn presign_upload(self, object_key, content_type, expires_seconds) {
  self.presign_calls.push((object_key, content_type, expires_seconds))
  {
    upload_method: "PUT",
    upload_url: self.object_url(object_key) + "?X-Amz-Signature=test",
    upload_headers: { "Content-Type": content_type },
    upload_fields: Map([]),
    file_field_name: "file",
    expires_in: DIRECT_UPLOAD_DEFAULT_EXPIRES,
  }
}

///|
impl FileStorage for FakeDirectStorage with fn stat_object(self, object_key) {
  self.stat_calls.push(object_key)
  self.stat_sizes.get(object_key)
}

///|
///|
/// 只提升自身 impl 内部直调的两个方法（假件只经 trait 被 service 调用，全列会吃 unused 警告）
extend FakeDirectStorage with FileStorage::{
  plan_object_with_id,
  object_url,
}

///|
/// 登录上下文（user_id 1001）
fn wb_ctx() -> @core.Ctx {
  @core.Ctx::make(Some(1001L), "1001")
}

///|
/// 测试临时目录：env WB_TEST_TMPDIR 优先（沙箱/CI 指定可写区），缺省系统临时目录。
/// raise 直抛：测试体里 tempdir 建不起来就该红，不该静默换目录
async fn wb_tmpdir(prefix : String) -> String raise {
  match @env.get_env_var("WB_TEST_TMPDIR") {
    Some(base) => {
      @fs.mkdir(base, recursive=true, allow_exist=true)
      base + "/" + prefix + @core.next_id().to_string()
    }
    None => @fs.tmpdir(prefix=prefix)
  }
}

///|
/// 会话折成串（断言用：DirectUploadSession 无 Eq）
fn session_text(s : DirectUploadSession?) -> String {
  match s {
    Some(v) => "\{v.status}|\{v.object_key}|\{v.size}|\{v.expires_in}"
    None => "none"
  }
}

///|
/// 造一行：字段给全（stored_of_row / 会话判定都要吃），attr 由调用方给
fn wb_row(id : Int64, create_user : Int64?, attr : String?) -> @entity.FileInfo {
  {
    id,
    url: "",
    size: Some(3L),
    size_info: Some("3B"),
    filename: Some(id.to_string() + ".apk"),
    original_filename: Some("a.apk"),
    base_path: Some("wb-root/202612"),
    path: Some("/202612/" + id.to_string() + ".apk"),
    ext: Some("apk"),
    content_type: Some("application/octet-stream"),
    platform: Some("local"),
    th_url: None,
    th_filename: None,
    th_size: None,
    th_size_info: None,
    th_content_type: None,
    object_id: Some(id.to_string()),
    object_type: Some("default"),
    attr,
    create_time: Some("2026-12-20 10:00:00"),
    create_user,
    update_time: Some("2026-12-20 10:00:00"),
    update_user: create_user,
  }
}

///|
/// 直传会话三件套（service + 假 DAO + 假存储）
fn wb_du() -> (FileInfoServiceImpl[FakeFileInfoDao, FakeDirectStorage], FakeFileInfoDao, FakeDirectStorage) {
  let dao : FakeFileInfoDao = { rows: Map([]), inserted: [], updated: [], deleted: [] }
  let storage : FakeDirectStorage = {
    presign_calls: [],
    stat_calls: [],
    stat_sizes: Map([]),
    removed: [],
  }
  ({ dao, storage }, dao, storage)
}

///|
/// 业务失败折成 "code|msg"（统一出口断言用）
fn err_text_of(e : @core.MldongError) -> String {
  "\{e.code()}|\{e.message()}"
}

///|
/// complete 的出口折成串：成功 "ok|url"，失败 "code|msg"
async fn[S : FileStorage] du_complete_text(
  svc : FileInfoServiceImpl[FakeFileInfoDao, S],
  ctx : @core.Ctx,
  id : Int64,
) -> String {
  try {
    let d = svc.complete_direct_upload(ctx, id)
    "ok|\{d.url}"
  } catch {
    e => err_text_of(e)
  }
}

///|
/// abort 的出口折成串：成功 "ok"，失败 "code|msg"
async fn[S : FileStorage] du_abort_text(
  svc : FileInfoServiceImpl[FakeFileInfoDao, S],
  ctx : @core.Ctx,
  id : Int64,
) -> String {
  try {
    svc.abort_direct_upload(ctx, id)
    "ok"
  } catch {
    e => err_text_of(e)
  }
}

///|
/// local 平台：initiate 统一失败「当前存储平台不支持直传」且不落 pending 行、
/// 不产生任何存储调用（§5 local-only 验收第 2 条）
async test "DU-S1 initiate：local 统一失败且不落行" {
  let dao : FakeFileInfoDao = { rows: Map([]), inserted: [], updated: [], deleted: [] }
  let storage = LocalStorage::make("wb-never-used")
  let svc : FileInfoServiceImpl[FakeFileInfoDao, LocalStorage] = { dao, storage }
  let mut code = 0
  let mut msg = ""
  let ok = try {
    let _ = svc.initiate_direct_upload(
      wb_ctx(),
      "a.apk",
      "application/vnd.android.package-archive",
      346030080L,
      "default",
    )
    true
  } catch {
    e => {
      code = e.code()
      msg = e.message()
      false
    }
  }
  assert_false(ok)
  assert_eq(code, 99999999)
  assert_eq(msg, "当前存储平台不支持直传")
  assert_eq(dao.inserted.length(), 0, msg="local 失败不得留下 pending 行")
  assert_eq(dao.rows.length(), 0)
}

///|
/// 入参闸：originalFilename 空串拒绝（controller 层还管 trim；service 这层也拦）
async test "DU-S2 initiate：originalFilename 空串拒绝且不碰存储" {
  let (svc, dao, storage) = wb_du()
  let mut msg = ""
  let ok = try {
    let _ = svc.initiate_direct_upload(wb_ctx(), "", "application/octet-stream", 1L, "default")
    true
  } catch {
    e => {
      msg = e.message()
      false
    }
  }
  assert_false(ok)
  assert_eq(msg, "请输入originalFilename")
  assert_eq(dao.rows.length(), 0)
  assert_eq(storage.presign_calls.length(), 0)
}

///|
/// 正向：行形状（key/pending/attr/归属）+ presign 入参 + 返回凭证原料
async test "DU-S3 initiate：正向行形状与凭证原料" {
  let (svc, dao, storage) = wb_du()
  let initiated = svc.initiate_direct_upload(
    wb_ctx(),
    "app-release.apk",
    "application/vnd.android.package-archive",
    346030080L,
    "default",
  )
  let id = initiated.file_info_id
  assert_true(id != 0L)
  // objectKey = {yyyyMM}/{fileInfoId}.{ext}，不带 objectType 前缀（url 列 varchar(64)）
  let key = initiated.object_key
  assert_true(key.has_suffix(id.to_string() + ".apk"), msg="objectKey=\{key}")
  assert_false(key.has_prefix("default/"), msg="objectKey 不得带 objectType 前缀")
  let ym = key[:6].to_owned()
  let mut ym_ok = true
  for ch in ym {
    if !(ch >= '0' && ch <= '9') {
      ym_ok = false
    }
  }
  assert_true(ym_ok, msg="objectKey 年月段应为 6 位数字：\{ym}")
  // presign 恰好一次，入参与契约同形
  assert_eq(storage.presign_calls.length(), 1)
  let (pk, pct, pexp) = storage.presign_calls[0]
  assert_eq(pk, key)
  assert_eq(pct, "application/vnd.android.package-archive")
  assert_eq(pexp, 0)
  // 凭证原料：PUT + 签名 URL + Content-Type 头 + 空表单 + file 字段名 + 900s
  let cred = initiated.credential
  assert_eq(cred.upload_method, "PUT")
  assert_true(cred.upload_url.contains(key), msg="uploadUrl 应含对象 key")
  assert_true(cred.upload_url.contains("X-Amz-Signature="), msg="uploadUrl 应含签名")
  assert_eq(cred.upload_headers.get("Content-Type"), Some("application/vnd.android.package-archive"))
  assert_eq(cred.upload_fields.length(), 0)
  assert_eq(cred.file_field_name, "file")
  assert_eq(cred.expires_in, 900)
  // 落行：pending 不预填 URL、字段与 key 对齐、attr 会话可读、归属正确
  assert_eq(dao.inserted.length(), 1)
  let row = dao.rows[id]
  assert_eq(row.url, "", msg="pending 行不应预填可用 URL")
  assert_eq(row.size, Some(346030080L))
  assert_eq(row.filename, Some(id.to_string() + ".apk"))
  assert_eq(row.original_filename, Some("app-release.apk"))
  assert_eq(row.path, Some("/" + key))
  assert_eq(row.base_path, Some("wb-root/" + ym))
  assert_eq(row.ext, Some("apk"))
  assert_eq(row.content_type, Some("application/vnd.android.package-archive"))
  assert_eq(row.platform, Some("minio"), msg="platform 应取存储端口自报的平台名")
  assert_eq(row.object_type, Some("default"))
  assert_eq(row.create_user, Some(1001L))
  assert_eq(
    session_text(direct_upload_session(row.attr)),
    "pending|\{key}|346030080|900",
  )
}

///|
/// complete 正向：stat 通过 → 回填 url/size/attr completed，返回与 upload 同形的行
async test "DU-S4 complete：stat 校验通过回填" {
  let (svc, dao, storage) = wb_du()
  let initiated = svc.initiate_direct_upload(wb_ctx(), "a.apk", "application/octet-stream", 3L, "default")
  let id = initiated.file_info_id
  let key = initiated.object_key
  storage.stat_sizes[key] = 3L
  let done = svc.complete_direct_upload(wb_ctx(), id)
  assert_eq(done.url, "https://storage.example.com/bucket/" + key)
  assert_eq(done.size, Some(3L))
  assert_eq(done.size_info, Some("3B"))
  assert_eq(session_text(direct_upload_session(done.attr)), "completed|\{key}|3|900")
  assert_eq(done.update_user, Some(1001L))
  assert_eq(dao.updated.length(), 1)
  assert_eq(storage.stat_calls.length(), 1)
  assert_eq(storage.stat_calls[0], key)
}

///|
/// complete 幂等：已完成会话重复调用返回同一结果，不重复 stat、不写审计
async test "DU-S5 complete：幂等不重复写" {
  let (svc, dao, storage) = wb_du()
  let id = 5001L
  let key = "202612/5001.apk"
  dao.rows[id] = wb_row(
    id,
    Some(1001L),
    Some(direct_upload_attr({ status: DU_COMPLETED, object_key: key, size: 3L, expires_in: 900 })),
  )
  let first = svc.complete_direct_upload(wb_ctx(), id)
  let second = svc.complete_direct_upload(wb_ctx(), id)
  assert_eq(first.url, second.url)
  assert_eq(second.url, "https://storage.example.com/bucket/" + key)
  assert_eq(dao.updated.length(), 0, msg="幂等路径不得写审计")
  assert_eq(storage.stat_calls.length(), 0, msg="幂等路径不得重复 stat")
}

///|
/// complete 负向：对象不存在「直传文件不存在」；大小不一致「直传文件大小不一致」
async test "DU-S6 complete：对象不存在与大小不一致分档" {
  let (svc, dao, storage) = wb_du()
  let initiated = svc.initiate_direct_upload(wb_ctx(), "a.apk", "application/octet-stream", 3L, "default")
  let id = initiated.file_info_id
  // 未上传（stat 表空）→ 对象不存在
  let mut msg = ""
  let ok = try {
    let _ = svc.complete_direct_upload(wb_ctx(), id)
    true
  } catch {
    e => {
      msg = e.message()
      false
    }
  }
  assert_false(ok)
  assert_eq(msg, "直传文件不存在")
  assert_eq(dao.updated.length(), 0, msg="校验失败不得回填")
  // 大小不一致
  storage.stat_sizes[initiated.object_key] = 4L
  let mut msg2 = ""
  let ok2 = try {
    let _ = svc.complete_direct_upload(wb_ctx(), id)
    true
  } catch {
    e => {
      msg2 = e.message()
      false
    }
  }
  assert_false(ok2)
  assert_eq(msg2, "直传文件大小不一致")
  assert_eq(dao.updated.length(), 0)
}

///|
/// complete/abort 会话判定：不存在 / 非直传（分片行、普通行）/ 非本用户统一「直传会话不存在」
async test "DU-S7 会话判定：不存在/非直传/非本用户统一失败" {
  let (svc, dao, storage) = wb_du()
  // 不存在
  assert_eq(du_complete_text(svc, wb_ctx(), 9001L), "99999999|直传会话不存在")
  assert_eq(du_abort_text(svc, wb_ctx(), 9001L), "99999999|直传会话不存在")
  // 分片行不是直传会话（attr 是 uploadId 段）
  let mp_id = 9002L
  dao.rows[mp_id] = wb_row(mp_id, Some(1001L), Some(multipart_attr("wb-upload-1", [1])))
  assert_eq(du_complete_text(svc, wb_ctx(), mp_id), "99999999|直传会话不存在")
  assert_eq(du_abort_text(svc, wb_ctx(), mp_id), "99999999|直传会话不存在")
  assert_true(dao.rows.contains(mp_id), msg="非直传行不得被误删")
  // 普通 upload 行（attr=None）同样不是
  let plain_id = 9003L
  dao.rows[plain_id] = wb_row(plain_id, Some(1001L), None)
  assert_eq(du_complete_text(svc, wb_ctx(), plain_id), "99999999|直传会话不存在")
  // 非本用户（行属于 999，当前用户 1001）
  let other_id = 9004L
  dao.rows[other_id] = wb_row(
    other_id,
    Some(999L),
    Some(direct_upload_attr({ status: DU_PENDING, object_key: "202612/9004.apk", size: 3L, expires_in: 900 })),
  )
  assert_eq(du_complete_text(svc, wb_ctx(), other_id), "99999999|直传会话不存在")
  assert_eq(du_abort_text(svc, wb_ctx(), other_id), "99999999|直传会话不存在")
  assert_eq(storage.removed.length(), 0, msg="非本用户行不得删对象")
}

///|
/// abort：pending 清行清对象；completed 拒绝「直传会话已完成，无法取消」；重复取消＝会话不存在
async test "DU-S8 abort：pending 清行清对象，completed 拒绝" {
  let (svc, dao, storage) = wb_du()
  let initiated = svc.initiate_direct_upload(wb_ctx(), "a.apk", "application/octet-stream", 3L, "default")
  let id = initiated.file_info_id
  // pending → 取消：对象尽力删除 + 行删除
  assert_eq(du_abort_text(svc, wb_ctx(), id), "ok")
  assert_false(dao.rows.contains(id), msg="取消后行应删除")
  assert_eq(storage.removed.length(), 1, msg="取消应尽力删除对象")
  // 重复取消（行已清）→ 统一「直传会话不存在」（幂等口径＝不再产生副作用）
  assert_eq(du_abort_text(svc, wb_ctx(), id), "99999999|直传会话不存在")
  assert_eq(storage.removed.length(), 1, msg="重复取消不得再删对象")
  // 已完成行 → 拒绝取消
  let done_id = 8001L
  dao.rows[done_id] = wb_row(
    done_id,
    Some(1001L),
    Some(direct_upload_attr({ status: DU_COMPLETED, object_key: "202612/8001.apk", size: 3L, expires_in: 900 })),
  )
  assert_eq(du_abort_text(svc, wb_ctx(), done_id), "99999999|直传会话已完成，无法取消")
  assert_true(dao.rows.contains(done_id), msg="已完成行不得被 abort 删掉")
  assert_eq(storage.removed.length(), 1)
}

///|
/// LocalStorage 端口面：presign 统一失败 / object_url 形状 / stat 存在·缺失·越界
async test "DU-S9 LocalStorage 端口面：presign/object_url/stat" {
  let dir = wb_tmpdir("wb-du-port-")
  let st = LocalStorage::make(dir)
  let mut code = 0
  let mut msg = ""
  let ok = try {
    let _ = st.presign_upload("202612/1.apk", "application/vnd.android.package-archive", 900)
    true
  } catch {
    e => {
      code = e.code()
      msg = e.message()
      false
    }
  }
  assert_false(ok)
  assert_eq((code, msg), (99999999, "当前存储平台不支持直传"))
  // object_url：首斜杠剥掉，前缀固定 /uploadfiles
  assert_eq(st.object_url("202612/1.apk"), "/uploadfiles/202612/1.apk")
  assert_eq(st.object_url("/202612/1.apk"), "/uploadfiles/202612/1.apk")
  // stat：缺失与越界都 None
  assert_eq(st.stat_object("202612/missing.bin"), None)
  assert_eq(st.stat_object("../../etc/passwd"), None)
  // 写一个真文件再 stat
  @fs.mkdir(dir + "/202612", recursive=true) catch {
    _ => ()
  }
  @fs.write_file(dir + "/202612/1.apk", b"hello", append=false) catch {
    _ => ()
  }
  assert_eq(st.stat_object("202612/1.apk"), Some(5L))
  // 清理
  @fs.rmdir(dir, recursive=true) catch {
    _ => ()
  }
}

///|
/// 回归：既有 upload / 分片四件套 / 下载读回（真 LocalStorage + 假 DAO）全链不受直传改动影响
async test "DU-S10 回归：upload/分片/download 全链" {
  let dir = wb_tmpdir("wb-du-reg-")
  let dao : FakeFileInfoDao = { rows: Map([]), inserted: [], updated: [], deleted: [] }
  let svc : FileInfoServiceImpl[FakeFileInfoDao, LocalStorage] = {
    dao,
    storage: LocalStorage::make(dir),
  }
  let ctx = wb_ctx()
  // 普通 upload（plan_object 重构后路径不变）
  let row = svc.upload_file(ctx, "回归.txt", b"hello mldong", "text/plain", "default")
  assert_eq(row.size, Some(12L))
  assert_true(row.url.has_prefix("/uploadfiles/"))
  assert_true(row.path.unwrap().has_prefix("/"))
  // 下载通道读回同字节
  let key = row.path.unwrap()[1:].to_owned()
  assert_eq(svc.read_object(ctx, key, 0L, 65536), b"hello mldong")
  // 分片四件套
  let (fid, _) = svc.initiate_multipart(ctx, 12L, "piece.txt", "text/plain", "default")
  svc.upload_part(ctx, fid, 1, b"hello ")
  svc.upload_part(ctx, fid, 2, b"mldong")
  let merged = svc.complete_multipart(ctx, fid)
  assert_eq(merged.size, Some(12L))
  let key2 = merged.path.unwrap()[1:].to_owned()
  assert_eq(svc.read_object(ctx, key2, 0L, 65536), b"hello mldong")
  // abort：清行
  let (fid2, _) = svc.initiate_multipart(ctx, 3L, "ab.txt", "text/plain", "default")
  svc.abort_multipart(ctx, fid2)
  assert_false(dao.rows.contains(fid2), msg="abort 后行应删除")
  // 清理
  @fs.rmdir(dir, recursive=true) catch {
    _ => ()
  }
}
