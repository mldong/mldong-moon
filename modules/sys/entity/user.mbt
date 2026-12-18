// sys_user 实体 —— 纯数据，零框架类型；类名去表前缀（sys_user → User）

///|
pub(all) struct User {
  mut id : Int64
  user_name : String
  real_name : String
  mut nick_name : String?
  mut avatar : String?
  mut password : String?
  mut salt : String?
  mut pwd_update_time : String?
  mut pwd_error_count : Int?
  mut pwd_lock_time : String?
  mut mobile_phone : String?
  mut tel : String?
  mut email : String?
  mut admin_type : Int?
  mut sex : Int?
  mut is_locked : Int?
  mut dept_id : Int64?
  mut post_id : Int64?
  mut remark : String?
  mut create_time : String?
  mut create_user : Int64?
  mut update_time : String?
  mut update_user : Int64?
  mut is_deleted : Int?
}

///|
/// 关联查询行：user + dept/post 名称（对齐 boot2 selectCustom 的 UserVO 投影）
pub(all) struct UserPageRow {
  user : User
  dept_name : String?
  dept_code : String?
  post_name : String?
  post_code : String?
}

///|
/// 登录鉴权用轻量视图：login_id 换算 + 超管判定 + 锁定检查（不拖全量实体）
pub(all) struct UserAuth {
  id : Int64
  user_name : String
  admin_type : Int?
  is_locked : Int?
  /// 密文与盐（登录密文校验用；超管/锁定判定不碰）
  password : String?
  salt : String?
  /// 口令安全三列（登录临时锁定/口令状态计算用；默认密码强制改密按实时盐比对）
  pwd_update_time : String?
  pwd_error_count : Int?
  pwd_lock_time : String?
}
