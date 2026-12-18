// sys_user 仓储端口 —— 签名只用 entity/core 类型（Wrapper 为 core 零 ORM 条件组），
// 零 moondb/moonmysql；业务怎么组合查询由 service 拼 Wrapper 传入

///|
pub(open) trait UserDao {
  async fn insert(Self, @entity.User) -> Int64 raise @core.MldongError
  async fn update(Self, @entity.User) -> Unit raise @core.MldongError
  /// 逻辑删除（表配置驱动）
  async fn remove_by_ids(Self, Array[Int64]) -> Unit raise @core.MldongError
  async fn find_by_id(Self, Int64) -> @entity.User? raise @core.MldongError
  /// 用户名查重（未删除范围内）
  async fn find_by_user_name(Self, String) -> @entity.User? raise @core.MldongError
  /// 手机号查单（SSO mobilePhone 身份映射/查重用；未删除范围内）
  async fn find_by_mobile_phone(Self, String) -> @entity.User? raise @core.MldongError
  /// SSO 自动建号：sys_user 行 + sys_user_role 关联行同一事务写入
  async fn insert_with_roles(Self, @entity.User, Array[Int64]) -> Unit raise @core.MldongError
  /// 关联分页（user + dept/post 名称）：Wrapper 由 service 组装（业务说了算），返回 (总数, 当页行)
  async fn page(Self, @core.Wrapper, Int, Int) -> (Int, Array[@entity.UserPageRow]) raise @core.MldongError
  /// 批量按 id 查（在线列表 join 用户名/超管位用）
  async fn find_by_ids(Self, Array[Int64]) -> Array[@entity.User] raise @core.MldongError
  /// 锁定/解锁（is_locked 1/0，逻辑删范围外不碰）
  async fn set_locked(Self, Array[Int64], Int) -> Unit raise @core.MldongError
  /// 改密（service 算好散列+盐传入；updatePwd/resetPassword 共用）：
  /// 写 password/salt/update_time + 口令安全三列——pwd_update_time 传 Some(now)=改密、None=重置
  /// （resetPwd 置空下次登录走强制改密）；pwd_error_count=0、pwd_lock_time=NULL 恒清。
  async fn update_password(Self, Int64, String, String, String?) -> Unit raise @core.MldongError
  /// 登录失败计数原子自增（pwd_error_count = COALESCE(pwd_error_count,0)+1），返回新值
  async fn bump_pwd_fail(Self, Int64) -> Int raise @core.MldongError
  /// 达阈值写临时锁定：pwd_lock_time=截止时间、pwd_error_count=0
  async fn apply_pwd_lock(Self, Int64, String) -> Unit raise @core.MldongError
  /// 清零失败计数与临时锁定（登录成功/到期自动解锁/unLocked 共用；显式 NULL）
  async fn clear_pwd_fail(Self, Int64) -> Unit raise @core.MldongError
  /// 下拉选项（userName/realName LIKE，上限 50，按创建时间倒序）
  async fn select_options(Self, String) -> Array[@entity.User] raise @core.MldongError
  /// 全量轻量用户（部门用户树用；未删除范围）
  async fn list_simple(Self) -> Array[@entity.User] raise @core.MldongError
}
