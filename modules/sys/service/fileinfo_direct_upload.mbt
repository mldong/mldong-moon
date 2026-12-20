// sys_file_info 的客户端直传腿 —— 契约 2026-12-20「对象存储客户端直传」立案 §3。
// 与 fileinfo_multipart.mbt 同包：pending 状态复用 sys_file_info.attr JSON（不新增表/列），
// 会话形状 `{"directUpload":{"status":"pending|completed","objectKey":"..","size":"..","expiresIn":900}}`。
// 台账怎么写归 fileinfo_service.mbt，对象怎么放归 file_storage.mbt 的 FileStorage 端口；
// 本栈只有 LocalStorage ⇒ initiate 在端口处统一业务失败「当前存储平台不支持直传」、
// 不落 pending 行，complete/abort 的会话判定仍全量实现（换 S3 后端即生效）。
// 口径与 GoFrame 参考实现（阶段一 canonical，mldong-goframe/master@6b8ab80）逐行对齐。

///|
/// initiate 的出口三件（controller 拼固定八键响应的原材料；fileInfoId 一律字符串防 JS 精度丢失）
pub(all) struct DirectUploadInitiated {
  file_info_id : Int64
  object_key : String
  credential : DirectUploadCredential
}

///|
/// 直传会话状态（与 GoFrame directUploadStatusPending/Completed 同形）
const DU_PENDING : String = "pending"

///|
const DU_COMPLETED : String = "completed"

///|
/// 直传会话（attr 的 directUpload 段）
priv struct DirectUploadSession {
  status : String
  object_key : String
  size : Int64
  expires_in : Int
}

///|
/// 会话 attr JSON：size 以字符串落（Json::Number 是 Double，64 位字节数走数字面量有精度风险；
/// 读侧数字/字符串双形态都收）
fn direct_upload_attr(session : DirectUploadSession) -> String {
  let obj : Json = {
    "directUpload": {
      "status": Json::string(session.status),
      "objectKey": Json::string(session.object_key),
      "size": Json::string(session.size.to_string()),
      "expiresIn": Json::number(session.expires_in.to_double()),
    },
  }
  obj.stringify()
}

///|
/// 从 attr 读直传会话；不是直传会话（无 directUpload 段 / status 或 objectKey 空 /
/// size 缺失或非法）一律 None——普通 upload 行（attr=NULL）与分片行（uploadId 段）都不会被误认
fn direct_upload_session(attr : String?) -> DirectUploadSession? {
  let j = @core.parse_ext(attr)
  match j {
    { "directUpload": inner, .. } => {
      let status = match @core.get_text(inner, "status") { Some(s) => s; None => return None }
      let key = match @core.get_text(inner, "objectKey") { Some(s) => s; None => return None }
      if status.is_empty() || key.is_empty() {
        return None
      }
      let size : Int64? = match inner {
        { "size": Number(n, ..), .. } => if n >= 0.0 { Some(n.to_int64()) } else { None }
        { "size": String(s), .. } =>
          match @core.parse_i64_lenient(s) {
            Some(v) => if v >= 0L { Some(v) } else { None }
            None => None
          }
        _ => None
      }
      let size = match size { Some(v) => v; None => return None }
      let expires = match inner {
        { "expiresIn": Number(n, ..), .. } => if n >= 0.0 { n.to_int() } else { 0 }
        _ => 0
      }
      Some({ status, object_key: key, size, expires_in: expires })
    }
    _ => None
  }
}

///|
/// complete/abort 的取行：不存在一律「直传会话不存在」——与分片的「文件信息不存在」分开
/// （契约 2026-12-20 §3.2/§3.3 钦定文案；不存在与非直传同话术，不泄露行是否存在）
async fn[R : @dao.FileInfoDao] direct_must_find_file_info(
  dao : R,
  id : Int64,
) -> @entity.FileInfo raise @core.MldongError {
  match dao.find_by_id(id) {
    Some(d) => d
    None => raise @core.MldongError::InvalidParam("直传会话不存在")
  }
}

///|
/// 会话归属闸：非本用户与不存在同档（§3.2/§3.3「不属于当前用户，统一失败」）
fn direct_owner_check(d : @entity.FileInfo, ctx : @core.Ctx) -> Unit raise @core.MldongError {
  if d.create_user != ctx.user_id {
    raise @core.MldongError::InvalidParam("直传会话不存在")
  }
}

///|
/// 申请直传凭证（§3.1）：服务端生成 fileInfoId 与对象 key（{yyyyMM}/{fileInfoId}.{ext}，
/// 不加 objectType 前缀——url 列 varchar(64) 且与既有 upload 规则一致），按分片 init 同形
/// 插入 pending 行（attr 记 directUpload 会话），再签发限对象 key、限 TTL 的凭证。
/// **签发在前、落行在后**：local 在 presign 处失败，天然不留 pending 行。
pub impl[R : @dao.FileInfoDao, S : FileStorage] FileInfoService for FileInfoServiceImpl[R, S] with fn initiate_direct_upload(
  self,
  ctx,
  original_filename,
  content_type,
  size,
  object_type,
) {
  if original_filename.is_empty() {
    raise @core.MldongError::InvalidParam("请输入originalFilename")
  }
  let now = @core.now_str()
  let ym = now[0:4].to_owned() + now[5:7].to_owned()
  let id = @core.next_id()
  let ext = filename_ext(original_filename)
  let stored = id.to_string() + (if ext.is_empty() { "" } else { "." + ext })
  let object_key = ym + "/" + stored
  let object = self.storage.plan_object_with_id(id.to_string(), original_filename, ym)
  // 先签发凭证再落行：不支持直传的平台（local）在这里统一业务失败，不留下 pending 行
  let cred = self.storage.presign_upload(object_key, content_type, 0)
  let expires_in = if cred.expires_in <= 0 { DIRECT_UPLOAD_DEFAULT_EXPIRES } else { cred.expires_in }
  let attr = direct_upload_attr({
    status: DU_PENDING,
    object_key,
    size,
    expires_in,
  })
  let d : @entity.FileInfo = {
    id,
    // pending 行不预填可用 URL：complete 通过 stat 校验回填后才对外可用（GoFrame 同形）
    url: "",
    size: Some(size),
    size_info: Some(size_info_of(size.to_int())),
    filename: Some(stored),
    original_filename: Some(original_filename),
    base_path: Some(object.base_path),
    path: Some(object.path),
    ext: if ext.is_empty() { None } else { Some(ext) },
    content_type: if content_type.is_empty() { None } else { Some(content_type) },
    // 端口没有 Platform()（本栈只有 local 一个实现）；将来接云后端时随端口扩
    platform: Some(self.storage.platform_name()),
    th_url: None,
    th_filename: None,
    th_size: None,
    th_size_info: None,
    th_content_type: None,
    object_id: Some(object.object_id),
    object_type: if object_type.is_empty() { None } else { Some(object_type) },
    attr: Some(attr),
    create_time: Some(now),
    create_user: ctx.user_id,
    update_time: Some(now),
    update_user: ctx.user_id,
  }
  let _ = self.dao.insert(d)
  { file_info_id: id, object_key, credential: cred }
}

///|
/// 完成直传登记（§3.2）：对对象存储 stat 校验存在且字节数等于 init 声明值，通过后回填
/// url/size/size_info/attr 并返回与 upload/completeMultipartUpload 同形的行；
/// 已完成会话重复调用幂等返回同一结果（不重复 stat、不写审计、不改状态）。
/// 不存在/非直传会话/非本用户统一「直传会话不存在」；对象不存在「直传文件不存在」；
/// 大小不一致「直传文件大小不一致」。客户端传的对象坐标一律不作数，真值只认服务端 stat。
pub impl[R : @dao.FileInfoDao, S : FileStorage] FileInfoService for FileInfoServiceImpl[R, S] with fn complete_direct_upload(
  self,
  ctx,
  file_info_id,
) {
  let d = direct_must_find_file_info(self.dao, file_info_id)
  direct_owner_check(d, ctx)
  let session = match direct_upload_session(d.attr) {
    Some(s) => s
    None => raise @core.MldongError::InvalidParam("直传会话不存在")
  }
  if session.status == DU_COMPLETED {
    // 幂等口径（GoFrame 同形）：url 列空的历史行只在**响应**里按对象 key 现算，不落库
    let url = if d.url.is_empty() { self.storage.object_url(session.object_key) } else { d.url }
    return { ..d, url }
  }
  if session.status != DU_PENDING {
    raise @core.MldongError::InvalidParam("直传会话不存在")
  }
  let actual = match self.storage.stat_object(session.object_key) {
    Some(n) => n
    None => raise @core.MldongError::InvalidParam("直传文件不存在")
  }
  if actual != session.size {
    raise @core.MldongError::InvalidParam("直传文件大小不一致")
  }
  let url = self.storage.object_url(session.object_key)
  let completed_attr = direct_upload_attr({
    status: DU_COMPLETED,
    object_key: session.object_key,
    size: actual,
    expires_in: session.expires_in,
  })
  let up : @entity.FileInfo = {
    ..d,
    url,
    size: Some(actual),
    size_info: Some(size_info_of(actual.to_int())),
    attr: Some(completed_attr),
    update_time: Some(@core.now_str()),
    update_user: ctx.user_id,
  }
  self.dao.update(up)
  up
}

///|
/// 取消直传（§3.3）：仅 pending 直传会话可取消——尽力删除对象（对象不存在按成功），
/// 再删台账行（与分片 abort 清行语义对齐）；已完成行拒绝取消（清理走既有 remove 权限接口）；
/// 不存在/非直传/非本用户或已清理后重复调用统一「直传会话不存在」。
pub impl[R : @dao.FileInfoDao, S : FileStorage] FileInfoService for FileInfoServiceImpl[R, S] with fn abort_direct_upload(
  self,
  ctx,
  file_info_id,
) {
  let d = direct_must_find_file_info(self.dao, file_info_id)
  direct_owner_check(d, ctx)
  let session = match direct_upload_session(d.attr) {
    Some(s) => s
    None => raise @core.MldongError::InvalidParam("直传会话不存在")
  }
  if session.status == DU_COMPLETED {
    raise @core.MldongError::InvalidParam("直传会话已完成，无法取消")
  }
  if session.status != DU_PENDING {
    raise @core.MldongError::InvalidParam("直传会话不存在")
  }
  // 尽力删除对象（GoFrame `_ = st.Delete(key)` 同形：对象侧失败不拦台账清理）
  try {
    self.storage.remove_object(stored_of_row(d))
  } catch {
    _ => ()
  }
  self.dao.remove_by_ids([file_info_id])
}
