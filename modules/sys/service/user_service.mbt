// sys_user 服务 —— 业务逻辑唯一收口（纯规则抽纯函数，IO 编排在方法内）；零 web/ORM 类型

///|
/// 纯规则：用户名/姓名非空与长度（moon_zod 已挡一层，这里守业务口径；测试不连库）
fn validate(req : @dto.UserSaveReq) -> String? {
  if req.user_name.length() < 2 || req.user_name.length() > 32 {
    Some("用户名长度须在 2~32 之间")
  } else if req.real_name.is_empty() {
    Some("姓名不能为空")
  } else {
    None
  }
}

///|
pub(open) trait UserService {
  /// ctx = 请求上下文（审计操作人/后续业务身份传播；controller @web.ctx_of 装配）
  async fn save(Self, @core.Ctx, @dto.UserSaveReq) -> Int64 raise @core.MldongError
  async fn update(Self, @core.Ctx, @dto.UserSaveReq) -> Unit raise @core.MldongError
  async fn remove_by_ids(Self, @core.Ctx, Array[Int64]) -> Unit raise @core.MldongError
  async fn find_by_id(Self, @core.Ctx, Int64) -> @entity.User raise @core.MldongError
  async fn page(Self, @core.Ctx, @dto.UserPageReq) -> (Int, Array[@entity.UserPageRow]) raise @core.MldongError
  /// 批量按 id 查（在线列表 join 用户名用，controller 编排 moon-token 枚举时取名称）
  async fn find_by_ids(Self, @core.Ctx, Array[Int64]) -> Array[@entity.User] raise @core.MldongError
  /// 锁定/解锁（locked=1/0）；返回实际处理条数
  async fn set_locked(Self, @core.Ctx, Array[Int64], Int) -> Int raise @core.MldongError
  /// 重置为默认密码（新盐 + md5(默认密码+盐)；超管跳过）；返回实际重置条数（boot2 resetPwd 同语义）
  async fn reset_password(Self, @core.Ctx, Array[Int64]) -> Int raise @core.MldongError
  /// 用户下拉选项（userName/realName LIKE，上限 50）
  async fn select_options(Self, @core.Ctx, String) -> Array[@entity.User] raise @core.MldongError
  /// 全量轻量用户（部门用户树用；未删除范围）
  async fn list_simple(Self, @core.Ctx) -> Array[@entity.User] raise @core.MldongError
  /// 修改个人信息（只动 realName/nickName/sex，其余字段忽略；对齐 boot2 ValidInfo 组）
  async fn update_info(Self, @core.Ctx, @dto.UserSaveReq) -> Unit raise @core.MldongError
  /// 修改个人密码（验旧密 md5(旧+盐)；新盐 + md5(新+盐)；boot2 updatePwd 同语义）
  async fn update_password(Self, @core.Ctx, Int64, String, String) -> Unit raise @core.MldongError
  /// 修改个人头像（boot2 updateAvatar：avatar 存 URL 串）
  async fn update_avatar(Self, @core.Ctx, Int64, String) -> Unit raise @core.MldongError
}

///|
pub(all) struct UserServiceImpl[R, H] {
  dao : R
  /// 口令历史仓储（historyCount>0 时比对/写入/裁剪；未启用不碰）
  history_dao : H
  /// 默认密码明文取值（boot2 ConstantContextHolder.getDefaultPassword 同位：
  /// 配置 holder/env 优先，缺省 123456——构造方注入，service 不依赖 holder 类型）
  mut default_password_of : () -> String
  /// 口令安全总开关（PWD_ENABLED，默认关闭）与策略 JSON（PWD_CONFIG）读取链
  mut pwd_enabled_of : () -> Bool
  mut pwd_config_of : () -> String
}

///|
pub impl[R : @dao.UserDao, H : @dao.UserPwdHistoryDao] UserService for UserServiceImpl[R, H] with fn save(self, ctx, req) {
  match validate(req) {
    Some(msg) => raise @core.MldongError::InvalidInput(msg)
    None => ()
  }
  // 业务规则：用户名查重（未删除范围内）
  match self.dao.find_by_user_name(req.user_name) {
    Some(_) => raise @core.MldongError::InvalidParam("用户名已存在: \{req.user_name}")
    None => ()
  }
  // 密码机制对齐 boot2 save：显式传 password 则采用，未传/空串回落默认密码（holder 可配）+ 8 位随机盐
  let raw_password = match req.password {
    Some(p) if !p.is_empty() => p
    _ => (self.default_password_of)()
  }
  let salt = @core.random_salt()
  let u : @entity.User = {
    id: @core.next_id(),
    user_name: req.user_name,
    real_name: req.real_name,
    nick_name: req.nick_name,
    avatar: None,
    password: Some(@core.md5_hex(raw_password + salt)),
    salt: Some(salt),
    // 口令安全三列：建号即写（对齐 ling-q-hub createBaseUser/C#）——开启后新建用户不误判“从未更换”
    pwd_update_time: Some(@core.now_str()),
    pwd_error_count: Some(0),
    pwd_lock_time: None,
    mobile_phone: req.mobile_phone,
    tel: req.tel,
    email: req.email,
    // 业务默认：普通管理员（boot2 AdminTypeEnum.COMMON_ADMIN）——分页"超管不可见"按 admin_type <> 1
    // 过滤，落 NULL 会因三值逻辑漏行，故 save 必给默认
    admin_type: Some(2),
    sex: req.sex,
    is_locked: Some(0),
    dept_id: req.dept_id,
    post_id: None,
    remark: req.remark,
    create_time: Some(@core.now_str()),
    create_user: ctx.user_id,
    update_time: Some(@core.now_str()),
    update_user: ctx.user_id,
    is_deleted: Some(0),
  }
  self.dao.insert(u)
}

///|
pub impl[R : @dao.UserDao, H : @dao.UserPwdHistoryDao] UserService for UserServiceImpl[R, H] with fn update(self, ctx, req) {
  match validate(req) {
    Some(msg) => raise @core.MldongError::InvalidInput(msg)
    None => ()
  }
  match self.dao.find_by_id(req.id) {
    None => raise @core.MldongError::NotFound("用户不存在: \{req.id}")
    Some(_) => ()
  }
  // 用户名查重（排除自身）
  match self.dao.find_by_user_name(req.user_name) {
    Some(other) => if other.id != req.id {
      raise @core.MldongError::InvalidParam("用户名已存在: \{req.user_name}")
    }
    None => ()
  }
  // 未传的可选字段落 N，BaseDao 构建 SET 时跳过（null 不覆盖语义在 builder 层统一）
  let u : @entity.User = {
    id: req.id,
    user_name: req.user_name,
    real_name: req.real_name,
    nick_name: req.nick_name,
    avatar: None,
    password: None,
    salt: None,
    pwd_update_time: None,
    pwd_error_count: None,
    pwd_lock_time: None,
    mobile_phone: req.mobile_phone,
    tel: req.tel,
    email: req.email,
    admin_type: None,
    sex: req.sex,
    is_locked: None,
    dept_id: req.dept_id,
    post_id: None,
    remark: req.remark,
    create_time: None,
    create_user: None,
    update_time: None,
    update_user: ctx.user_id,
    is_deleted: None,
  }
  self.dao.update(u)
}

///|
pub impl[R : @dao.UserDao, H : @dao.UserPwdHistoryDao] UserService for UserServiceImpl[R, H] with fn remove_by_ids(self, _ctx, ids) {
  if ids.is_empty() {
    raise @core.MldongError::InvalidInput("ids 不能为空")
  }
  self.dao.remove_by_ids(ids)
}

///|
pub impl[R : @dao.UserDao, H : @dao.UserPwdHistoryDao] UserService for UserServiceImpl[R, H] with fn find_by_id(
  self,
  _ctx,
  id,
) {
  match self.dao.find_by_id(id) {
    Some(u) => u
    None => raise @core.MldongError::NotFound("用户不存在: \{id}")
  }
}

///|
pub impl[R : @dao.UserDao, H : @dao.UserPwdHistoryDao] UserService for UserServiceImpl[R, H] with fn page(self, _ctx, req) {
  // 业务硬条件（对齐 boot2 page 语义）+ m_ 动态条件（通用查询件解析，mldong 框架同约定）
  let w = @core.where_()
  let _ = w.eq("t.is_deleted", @core.I(0))
  // 超级管理员不可见（boot2：ne t.admin_type, SUPER_ADMIN(1)）
  let _ = w.ne("t.admin_type", @core.I(1))
  let _ = w.append(req.m)
  // 关键字：多列 OR 模糊（searchKeys 前端可带表别名；缺省姓名/用户名双列）
  let (kw, keys) = @core.parse_keywords_with_raw(
    req.keywords, req.search_keys,
    default_search_keys=["t.real_name", "t.user_name"],
  )
  if !kw.is_empty() && !keys.is_empty() {
    let ors : Array[String] = []
    let params : Array[@core.SqlValue] = []
    for c in keys {
      ors.push("\{c} like ?")
      params.push(@core.S("%\{kw}%"))
    }
    let _ = w.raw("(\{ors.join(" or ")})", params)
  }
  self.dao.page(w, req.page_num, req.page_size)
}

///|
///|
pub impl[R : @dao.UserDao, H : @dao.UserPwdHistoryDao] UserService for UserServiceImpl[R, H] with fn find_by_ids(self, _ctx, ids) {
  if ids.is_empty() {
    return []
  }
  self.dao.find_by_ids(ids)
}

///|
pub impl[R : @dao.UserDao, H : @dao.UserPwdHistoryDao] UserService for UserServiceImpl[R, H] with fn set_locked(
  self,
  _ctx,
  ids,
  locked,
) {
  if ids.is_empty() {
    raise @core.MldongError::InvalidInput("ids 不能为空")
  }
  self.dao.set_locked(ids, locked)
  // 解锁（unLocked）额外清失败计数与临时锁定（对齐契约 §5.3.5 / C#；显式置空 pwd_lock_time）
  if locked == 0 {
    for id in ids {
      self.dao.clear_pwd_fail(id)
    }
  }
  ids.length()
}

///|
pub impl[R : @dao.UserDao, H : @dao.UserPwdHistoryDao] UserService for UserServiceImpl[R, H] with fn reset_password(self, _ctx, ids) {
  if ids.is_empty() {
    raise @core.MldongError::InvalidInput("ids 不能为空")
  }
  let mut n = 0
  for id in ids {
    match self.dao.find_by_id(id) {
      // 超管不允许重置（boot2 resetPwd 同过滤）
      Some(u) => if u.admin_type != Some(1) {
        let salt = @core.random_salt()
        // pwd_update_time=NULL → 开启后下次登录走强制改密；清零计数/置空锁（对齐 C#，恒执行）
        self.dao.update_password(id, @core.md5_hex((self.default_password_of)() + salt), salt, None)
        n = n + 1
      }
      None => ()
    }
  }
  n
}

///|
pub impl[R : @dao.UserDao, H : @dao.UserPwdHistoryDao] UserService for UserServiceImpl[R, H] with fn select_options(self, _ctx, keywords) {
  self.dao.select_options(keywords)
}

///|
pub impl[R : @dao.UserDao, H : @dao.UserPwdHistoryDao] UserService for UserServiceImpl[R, H] with fn list_simple(self, _ctx) {
  self.dao.list_simple()
}

///|
pub impl[R : @dao.UserDao, H : @dao.UserPwdHistoryDao] UserService for UserServiceImpl[R, H] with fn update_info(self, ctx, req) {
  let old = match self.dao.find_by_id(req.id) {
    Some(u) => u
    None => raise @core.MldongError::NotFound("用户不存在: \{req.id}")
  }
  // 只动个人信息组字段（boot2 ValidInfo：realName/nickName/sex），其余原样保留
  //（real_name 不可变字段，重构整记录提交；update_cols 之外的列本就不写）
  let u : @entity.User = {
    id: old.id,
    user_name: old.user_name,
    real_name: req.real_name,
    nick_name: req.nick_name,
    avatar: old.avatar,
    password: old.password,
    salt: old.salt,
    pwd_update_time: old.pwd_update_time,
    pwd_error_count: old.pwd_error_count,
    pwd_lock_time: old.pwd_lock_time,
    mobile_phone: old.mobile_phone,
    tel: old.tel,
    email: old.email,
    admin_type: old.admin_type,
    sex: req.sex,
    is_locked: old.is_locked,
    dept_id: old.dept_id,
    post_id: old.post_id,
    remark: old.remark,
    create_time: old.create_time,
    create_user: old.create_user,
    update_time: Some(@core.now_str()),
    update_user: ctx.user_id,
    is_deleted: old.is_deleted,
  }
  self.dao.update(u)
}

///|
pub impl[R : @dao.UserDao, H : @dao.UserPwdHistoryDao] UserService for UserServiceImpl[R, H] with fn update_password(
  self,
  _ctx,
  id,
  old_password,
  new_password,
) {
  let u = match self.dao.find_by_id(id) {
    Some(u) => u
    None => raise @core.MldongError::NotFound("用户不存在: \{id}")
  }
  // 1. 新旧相同 → 10000004（契约 §5.3.4 第 2 步；moon 新引入，码/文案对齐 Java canonical）
  if new_password == old_password {
    raise @core.MldongError::BizCode(@core.CODE_PWD_REPEAT, @core.MSG_PWD_REPEAT)
  }
  // 2. 旧密校验（moon 既有口径 99990004「旧密码不正确」，不对齐其它栈 10000002——base-contract 记账差异）
  if !@core.password_matches(old_password, u.password, u.salt) {
    raise @core.MldongError::Business("旧密码不正确")
  }
  // 3. 策略面（PWD_ENABLED=true 且 PWD_CONFIG 合法 JSON 对象才生效；非法降级未启用并 warn）
  let cfg = if (self.pwd_enabled_of)() {
    let parsed = @core.parse_pwd_config((self.pwd_config_of)())
    if parsed is None {
      println("[pwd] 口令安全已开启但 PWD_CONFIG 缺失或非法（需为 JSON 对象），按未启用处理")
    }
    parsed
  } else {
    None
  }
  match cfg {
    Some(c) => {
      // 3a. 强度校验（全员含超管；不满足回 10041025 + 明细）
      if c.strength_enabled {
        match @core.check_strength(new_password, u.user_name, c) {
          Some(detail) => raise @core.MldongError::BizCode(@core.CODE_WEAK, detail)
          None => ()
        }
      }
      // 3b. 新密码不得为系统默认密码（无条件，不受 strengthEnabled 控制）
      if new_password == (self.default_password_of)() {
        raise @core.MldongError::BizCode(@core.CODE_WEAK, @core.MSG_DEFAULT_PASSWORD)
      }
      // 3c. 历史比对（historyCount>0）：先比当前密码（当前盐），再比最近 N 条（各自盐）
      if c.history_count > 0 {
        if @core.password_matches(new_password, u.password, u.salt) {
          raise @core.MldongError::BizCode(@core.CODE_IN_HISTORY, @core.MSG_IN_HISTORY)
        }
        for h in self.history_dao.recent(u.id, c.history_count) {
          if @core.password_matches(new_password, h.password, h.salt) {
            raise @core.MldongError::BizCode(@core.CODE_IN_HISTORY, @core.MSG_IN_HISTORY)
          }
        }
      }
    }
    None => {
      // 关闭态保持 moon 既有最小长度闸（moon 现样记账保留；开启后由 minLength/strengthEnabled 接管）
      if new_password.length() < 6 {
        raise @core.MldongError::InvalidInput("新密码长度至少 6 位")
      }
    }
  }
  // 4. 盐轮换 + 落库（新盐哈希 + 新盐同时写；pwd_update_time=now、计数清零、锁定置空——显式 NULL）
  let salt = @core.random_salt()
  self.dao.update_password(id, @core.md5_hex(new_password + salt), salt, Some(@core.now_str()))
  // 5. 写历史 + 裁剪（启用且 historyCount>0：只存改密前密文+盐，按 id desc 留最近 N 条）
  match cfg {
    Some(c) =>
      if c.history_count > 0 {
        match u.password {
          Some(old_hash) => {
            self.history_dao.insert(
              @entity.UserPwdHistory::{
                id: @core.next_id(),
                user_id: id,
                password: Some(old_hash),
                salt: u.salt,
                create_time: Some(@core.now_str()),
              },
            )
            self.history_dao.trim(id, c.history_count)
          }
          None => ()
        }
      }
    None => ()
  }
}

///|
pub impl[R : @dao.UserDao, H : @dao.UserPwdHistoryDao] UserService for UserServiceImpl[R, H] with fn update_avatar(
  self,
  ctx,
  id,
  avatar,
) {
  let old = match self.dao.find_by_id(id) {
    Some(u) => u
    None => raise @core.MldongError::NotFound("用户不存在: \{id}")
  }
  let u : @entity.User = {
    id: old.id,
    user_name: old.user_name,
    real_name: old.real_name,
    nick_name: old.nick_name,
    avatar: Some(avatar),
    password: old.password,
    salt: old.salt,
    pwd_update_time: old.pwd_update_time,
    pwd_error_count: old.pwd_error_count,
    pwd_lock_time: old.pwd_lock_time,
    mobile_phone: old.mobile_phone,
    tel: old.tel,
    email: old.email,
    admin_type: old.admin_type,
    sex: old.sex,
    is_locked: old.is_locked,
    dept_id: old.dept_id,
    post_id: old.post_id,
    remark: old.remark,
    create_time: old.create_time,
    create_user: old.create_user,
    update_time: Some(@core.now_str()),
    update_user: ctx.user_id,
    is_deleted: old.is_deleted,
  }
  self.dao.update(u)
}

pub extend UserServiceImpl with UserService::{
  page,
  remove_by_ids,
  save,
  find_by_id,
  update,
  find_by_ids,
  set_locked,
  reset_password,
  select_options,
  update_info,
  update_password,
  update_avatar,
  list_simple,
}
