// sys_user_pwd_history 仓储端口 —— 口令历史（改密前的密文+盐；比对按各自盐重算）。
// 表无 is_deleted（物理删，契约 §5.3.6 schema）；历史裁剪按 id desc 只留最近 N 条。

///|
pub(open) trait UserPwdHistoryDao {
  /// 最近 N 条历史（id 倒序）
  async fn recent(Self, user_id : Int64, limit : Int) -> Array[@entity.UserPwdHistory] raise @core.MldongError
  /// 插入一条历史
  async fn insert(Self, @entity.UserPwdHistory) -> Unit raise @core.MldongError
  /// 裁剪：只保留最近 keep 条（id 倒序，删其余）
  async fn trim(Self, user_id : Int64, keep : Int) -> Unit raise @core.MldongError
}
