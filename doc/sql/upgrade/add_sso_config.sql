-- =====================================================================
-- add_sso_config.sql · 跨系统单点登录（SSO）：sys_config.content 扩容 + 默认配置行
-- 幂等：ALTER MODIFY 可重复执行；配置行按 code + is_deleted=0 判存在后插入。
-- 密钥类（SSO_VERIFY_KEY_{对端编码} / SSO_VERIFY_KEY）只走环境变量，不入库。
-- 用法：mysql --default-character-set=utf8mb4 -h <host> -u<user> -p <库名> < add_sso_config.sql
-- =====================================================================

ALTER TABLE `sys_config` MODIFY COLUMN `content` text COMMENT '配置内容';

INSERT INTO `sys_config`
  (`id`,`name`,`code`,`group_code`,`content`,`is_sys`,`enabled`,`remark`,`create_time`,`create_user`,`update_time`,`update_user`,`is_deleted`)
SELECT 2099000000000000101,'单点登录开关','SSO_ENABLED','default','false',1,1,'单点登录总开关（true/false）','2026-12-16 00:00:00.000',1,'2026-12-16 00:00:00.000',1,0
WHERE NOT EXISTS (
  SELECT 1 FROM `sys_config` WHERE `code`='SSO_ENABLED' AND `is_deleted`=0
);

INSERT INTO `sys_config`
  (`id`,`name`,`code`,`group_code`,`content`,`is_sys`,`enabled`,`remark`,`create_time`,`create_user`,`update_time`,`update_user`,`is_deleted`)
SELECT 2099000000000000102,'单点登录配置','SSO_CONFIG','default','{"systemCode":"","ticketTtlSeconds":60,"trustedSystems":[]}',1,1,'单点登录配置 JSON，密钥走环境变量','2026-12-16 00:00:00.000',1,'2026-12-16 00:00:00.000',1,0
WHERE NOT EXISTS (
  SELECT 1 FROM `sys_config` WHERE `code`='SSO_CONFIG' AND `is_deleted`=0
);
