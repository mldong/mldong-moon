// sys_user_pwd_history 实体 —— 口令历史（每条独立盐；改密前的密文+盐入历史，比对按各自盐重算）
// 纯数据，零框架类型。

///|
pub(all) struct UserPwdHistory {
  id : Int64
  user_id : Int64
  /// 历史密文（改密前的 password）
  password : String?
  /// 历史盐（改密前的 salt）
  salt : String?
  create_time : String?
}
