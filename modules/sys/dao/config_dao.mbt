// sys_config 仓储端口 —— 签名只用 entity/core 类型（Wrapper 为 core 零 ORM 条件组）
// 〔cmd/gen 生成，可手改；重生成会覆盖本文件〕

///|
pub(open) trait ConfigDao {
  async fn insert(Self, @entity.Config) -> Int64 raise @core.MldongError
  async fn update(Self, @entity.Config) -> Unit raise @core.MldongError
  /// 逻辑删除（表配置驱动）
  async fn remove_by_ids(Self, Array[Int64]) -> Unit raise @core.MldongError
  async fn find_by_id(Self, Int64) -> @entity.Config? raise @core.MldongError
  /// 按唯一编码查未删除行（单配置端点 UC-0117：code + is_deleted=0，base_where 自动补未删）
  async fn find_by_code(Self, String) -> @entity.Config? raise @core.MldongError
  /// 批量按 id 查（remove 前收标识刷缓存等场景）
  async fn find_by_ids(Self, Array[Int64]) -> Array[@entity.Config] raise @core.MldongError
  /// 唯一编码校验（boot2 checkUnique 同位一行调：存在且排除自身即 Conflict）
  async fn check_unique(Self, String, Int64?, String) -> Unit raise @core.MldongError
  /// 分页：Wrapper 由 service 组装（业务说了算），返回 (总数, 当页行)
  async fn page(Self, @core.Wrapper, Int, Int) -> (Int, Array[@entity.Config]) raise @core.MldongError
}
