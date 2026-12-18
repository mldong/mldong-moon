// 跨系统单点登录（SSO）业务编排：取票 / 验票防重放 / 自动建号。
// 纯规则与票据签名在 core/sso.mbt；本层只做 DAO/Redis 编排，HTTP 与登录签发在 controller。

///|
pub(open) trait SsoService {
  async fn issue_ticket(Self, Int64, String, String) -> @core.SsoTicketResult raise @core.SsoError
  async fn exchange(Self, String) -> @entity.User raise @core.SsoError
}

///|
pub(all) struct SsoServiceImpl[U, D, R, P] {
  user_dao : U
  dept_dao : D
  role_dao : R
  post_dao : P
  enabled_of : () -> Bool
  config_of : () -> String
}

///|
fn db_err(e : @core.MldongError) -> @core.SsoError {
  @core.sso_internal(e.message())
}

///|
const CREATE_LOCK_PREFIX : String = "mldong:sso:create:"

///|
const CREATE_LOCK_TTL : Int64 = 30L

///|
const CREATE_LOCK_RETRY_TIMES : Int = 5

///|
async fn redis_nx_ex(key : String, ttl_seconds : Int64) -> Result[Bool, String] noraise {
  let cfg = @core.RedisConfig::from_env()
  let client = (if cfg.password.is_empty() {
    @redis.connect(cfg.host, port=cfg.port, db=cfg.db)
  } else {
    @redis.connect(cfg.host, port=cfg.port, password=cfg.password, db=cfg.db)
  }) catch {
    e => {
      println("[sso] redis connect failed: \{e}")
      return Err("redis connect failed")
    }
  }
  let ttl = if ttl_seconds < 1L { 1L } else { ttl_seconds }
  let value = client.send(["SET", key, "1", "NX", "EX", ttl.to_string()]) catch {
    e => {
      let _ = e
      client.close()
      return Err("redis send failed")
    }
  }
  client.close()
  match value {
    @redis.RedisValue::SimpleString("OK") => Ok(true)
    @redis.RedisValue::BulkString(_) => Ok(false)
    @redis.RedisValue::Error(msg) => Err(msg)
    _ => Err("unexpected redis response")
  }
}

///|
async fn redis_del(key : String) -> Unit noraise {
  let cfg = @core.RedisConfig::from_env()
  let client = (if cfg.password.is_empty() {
    @redis.connect(cfg.host, port=cfg.port, db=cfg.db)
  } else {
    @redis.connect(cfg.host, port=cfg.port, password=cfg.password, db=cfg.db)
  }) catch {
    e => {
      println("[sso] redis connect failed: \{e}")
      return
    }
  }
  let _ = try {
    let _ = client.send(["DEL", key])
    true
  } catch {
    _ => false
  }
  client.close()
}

///|
fn parse_required_id(raw : String) -> Int64? {
  let trimmed = raw.trim().to_owned()
  if trimmed.is_empty() {
    return None
  }
  let mut start = 0
  if trimmed.get_char(0) is Some('-') {
    start = 1
  }
  if start == trimmed.length() {
    return None
  }
  for i in start..<trimmed.length() {
    match trimmed.get_char(i) {
      Some(ch) => if ch < '0' || ch > '9' {
        return None
      }
      None => return None
    }
  }
  try {
    Some(@string.parse_int64(trimmed))
  } catch {
    _ => None
  }
}

///|
async fn[U : @dao.UserDao] find_sso_user(
  dao : U,
  identity_field : String,
  identity_value : String,
) -> @entity.User? raise @core.SsoError {
  if identity_field == "mobilePhone" {
    dao.find_by_mobile_phone(identity_value) catch {
      e => raise db_err(e)
    }
  } else {
    dao.find_by_user_name(identity_value) catch {
      e => raise db_err(e)
    }
  }
}

///|
async fn[U : @dao.UserDao, D : @dao.DeptDao, R : @dao.RoleDao, P : @dao.PostDao] SsoServiceImpl::do_create_user(
  self : SsoServiceImpl[U, D, R, P],
  identity_field : String,
  claims : @core.SsoClaims,
  trusted : @core.SsoTrustedSystem,
) -> @entity.User raise @core.SsoError {
  let mobile = claims.mobile_phone.trim().to_owned()
  if mobile.is_empty() {
    raise @core.fail_user_create()
  }
  if trusted.default_dept_id.trim().to_owned().is_empty() ||
    trusted.default_role_ids.is_empty() {
    raise @core.fail_user_create()
  }
  let dept_id = match parse_required_id(trusted.default_dept_id) {
    Some(v) => v
    None => raise @core.fail_user_create()
  }
  let dept_found = self.dept_dao.find_by_id(dept_id) catch {
    e => raise db_err(e)
  }
  if dept_found is None {
    raise @core.fail_user_create()
  }
  let role_ids : Array[Int64] = []
  for raw in trusted.default_role_ids {
    let role_id = match parse_required_id(raw) {
      Some(v) => v
      None => raise @core.fail_user_create()
    }
    let role_found = self.role_dao.find_by_id(role_id) catch {
      e => raise db_err(e)
    }
    if role_found is None {
      raise @core.fail_user_create()
    }
    if !role_ids.contains(role_id) {
      role_ids.push(role_id)
    }
  }
  let mut post_id : Int64? = None
  if !trusted.default_post_id.trim().to_owned().is_empty() {
    let pid = match parse_required_id(trusted.default_post_id) {
      Some(v) => v
      None => raise @core.fail_user_create()
    }
    let post_found = self.post_dao.find_by_id(pid) catch {
      e => raise db_err(e)
    }
    if post_found is None {
      raise @core.fail_user_create()
    }
    post_id = Some(pid)
  }
  let same_name = find_sso_user(self.user_dao, "userName", claims.sub)
  if same_name is Some(_) {
    raise @core.fail_user_create()
  }
  let same_mobile = find_sso_user(self.user_dao, "mobilePhone", mobile)
  if same_mobile is Some(_) {
    raise @core.fail_user_create()
  }
  let now = @core.now_str()
  let salt = @core.random_salt()
  let plain = @core.random_salt() +
    @core.random_salt() +
    @core.random_salt() +
    @core.random_salt()
  let real_name = if claims.name.is_empty() {
    claims.sub
  } else {
    claims.name
  }
  let user : @entity.User = {
    id: @core.next_id(),
    user_name: claims.sub,
    real_name,
    nick_name: None,
    avatar: None,
    password: Some(@core.md5_hex(plain + salt)),
    salt: Some(salt),
    // 口令安全三列：建号即写（对齐 C# createBaseUser）——防止开启后 SSO 建号用户被判“从未更换→已过期”
    pwd_update_time: Some(now),
    pwd_error_count: Some(0),
    pwd_lock_time: None,
    mobile_phone: Some(mobile),
    tel: None,
    email: None,
    admin_type: Some(2),
    sex: Some(3),
    is_locked: Some(0),
    dept_id: Some(dept_id),
    post_id,
    remark: Some("SSO 自动创建（来源 " + claims.iss + "）"),
    create_time: Some(now),
    create_user: Some(1L),
    update_time: Some(now),
    update_user: Some(1L),
    is_deleted: Some(0),
  }
  let insert_res : Result[Unit, String] = try {
    self.user_dao.insert_with_roles(user, role_ids)
    Ok(())
  } catch {
    e => Err(e.message())
  }
  match insert_res {
    Ok(_) => user
    Err(_) => {
      // 并发场景回查：另一实例可能已建号
      match find_sso_user(self.user_dao, identity_field, claims.sub) {
        Some(existing) => existing
        None => raise @core.fail_user_create()
      }
    }
  }
}

///|
async fn[U : @dao.UserDao, D : @dao.DeptDao, R : @dao.RoleDao, P : @dao.PostDao] SsoServiceImpl::create_user_with_lock(
  self : SsoServiceImpl[U, D, R, P],
  identity_field : String,
  claims : @core.SsoClaims,
  trusted : @core.SsoTrustedSystem,
) -> @entity.User raise @core.SsoError {
  let lock_key = CREATE_LOCK_PREFIX + identity_field + ":" + claims.sub
  for _ in 0..<CREATE_LOCK_RETRY_TIMES {
    let existing = find_sso_user(self.user_dao, identity_field, claims.sub)
    if existing is Some(u) {
      return u
    }
    let locked = match redis_nx_ex(lock_key, CREATE_LOCK_TTL) {
      Ok(v) => v
      Err(msg) => raise @core.sso_internal("redis: " + msg)
    }
    if locked {
      errdefer {
        try {
          @async.protect_from_cancel(async fn() noraise { redis_del(lock_key) })
        } catch {
          _ => ()
        }
      }
      let created = self.do_create_user(identity_field, claims, trusted)
      redis_del(lock_key)
      return created
    }
    @async.sleep(100)
  }
  raise @core.fail_user_create()
}

///|
pub impl[U : @dao.UserDao, D : @dao.DeptDao, R : @dao.RoleDao, P : @dao.PostDao] SsoService for SsoServiceImpl[U, D, R, P] with fn issue_ticket(
  self,
  user_id,
  target,
  redirect,
) {
  if !(self.enabled_of)() {
    raise @core.fail_disabled()
  }
  let cfg = @core.parse_sso_config((self.config_of)())
  let user = self.user_dao.find_by_id(user_id) catch {
    e => raise db_err(e)
  }
  let user = match user {
    Some(u) => u
    None => raise @core.fail_ticket()
  }
  let info : @core.SsoUserInfo = {
    user_name: user.user_name,
    real_name: user.real_name,
    mobile_phone: match user.mobile_phone {
      Some(v) => v
      None => ""
    },
  }
  @core.issue_sso_ticket(true, cfg, info, target, redirect)
}

///|
pub impl[U : @dao.UserDao, D : @dao.DeptDao, R : @dao.RoleDao, P : @dao.PostDao] SsoService for SsoServiceImpl[U, D, R, P] with fn exchange(
  self,
  ticket,
) {
  if !(self.enabled_of)() {
    raise @core.fail_disabled()
  }
  let cfg = @core.parse_sso_config((self.config_of)())
  let now = @core.epoch_secs()
  let verified = @core.verify_sso_ticket(cfg, ticket, now)
  let consumed = match redis_nx_ex(verified.replay_key, verified.replay_ttl_seconds) {
    Ok(v) => v
    Err(msg) => raise @core.sso_internal("redis: " + msg)
  }
  if !consumed {
    raise @core.fail_replayed()
  }
  let claims = verified.claims
  let trusted = match cfg.find_trusted_system(claims.iss) {
    Some(t) => t
    None => raise @core.fail_ticket()
  }
  let identity_field = trusted.normalized_identity_field()
  let user = match find_sso_user(self.user_dao, identity_field, claims.sub) {
    Some(u) => u
    None => {
      if !trusted.auto_create {
        raise @core.fail_user_not_found()
      }
      self.create_user_with_lock(identity_field, claims, trusted)
    }
  }
  if user.is_locked == Some(1) {
    raise @core.fail_locked()
  }
  user
}

///|
pub extend SsoServiceImpl with SsoService::{ issue_ticket, exchange }
