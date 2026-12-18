-- =====================================================================
-- add_pwd_policy.sql · 口令安全（密码策略，默认关闭）：sys_user 三列 + 口令历史表 + 两行配置种子
-- 幂等：列用 information_schema 判存在（MySQL 5.7 无 ADD COLUMN IF NOT EXISTS）；
--       表 CREATE TABLE IF NOT EXISTS；配置行按 code + is_deleted=0 判存在后插入；
--       存量用户 pwd_update_time 一次性回填 COALESCE(update_time, create_time, NOW())。
-- 用法：mysql --default-character-set=utf8mb4 -h <host> -u<user> -p <库名> < add_pwd_policy.sql
-- 连跑两次应无副作用（第二次列/表/种子均已存在，回填影响 0 行）。
-- =====================================================================

-- 1) sys_user 三列（密码最近修改时间 / 连续登录失败次数 / 失败锁定截止时间）
SET @pwd_update_exists = (
  SELECT COUNT(*) FROM information_schema.COLUMNS
  WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'sys_user' AND COLUMN_NAME = 'pwd_update_time'
);
SET @sql = IF(@pwd_update_exists = 0,
  'ALTER TABLE `sys_user` ADD COLUMN `pwd_update_time` datetime(3) NULL DEFAULT NULL COMMENT ''密码最近修改时间''',
  'SELECT 1');
PREPARE stmt FROM @sql; EXECUTE stmt; DEALLOCATE PREPARE stmt;

SET @pwd_error_exists = (
  SELECT COUNT(*) FROM information_schema.COLUMNS
  WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'sys_user' AND COLUMN_NAME = 'pwd_error_count'
);
SET @sql = IF(@pwd_error_exists = 0,
  'ALTER TABLE `sys_user` ADD COLUMN `pwd_error_count` int NULL DEFAULT 0 COMMENT ''连续登录失败次数''',
  'SELECT 1');
PREPARE stmt FROM @sql; EXECUTE stmt; DEALLOCATE PREPARE stmt;

SET @pwd_lock_exists = (
  SELECT COUNT(*) FROM information_schema.COLUMNS
  WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'sys_user' AND COLUMN_NAME = 'pwd_lock_time'
);
SET @sql = IF(@pwd_lock_exists = 0,
  'ALTER TABLE `sys_user` ADD COLUMN `pwd_lock_time` datetime(3) NULL DEFAULT NULL COMMENT ''失败锁定截止时间''',
  'SELECT 1');
PREPARE stmt FROM @sql; EXECUTE stmt; DEALLOCATE PREPARE stmt;

-- 2) 口令历史表（每条历史自带独立盐；接口不返回口令/盐/历史）
CREATE TABLE IF NOT EXISTS `sys_user_pwd_history` (
  `id` bigint NOT NULL COMMENT '主键ID',
  `user_id` bigint NOT NULL COMMENT '用户ID',
  `password` varchar(64) DEFAULT NULL COMMENT '历史密码（密文）',
  `salt` varchar(10) DEFAULT NULL COMMENT '历史密码盐',
  `create_time` datetime(3) DEFAULT NULL COMMENT '创建时间',
  PRIMARY KEY (`id`),
  KEY `idx_sys_user_pwd_history_user_id` (`user_id`)
) COMMENT='用户密码历史';

-- 3) 两行配置种子（group_code='default'；不新增 pwd 分组字典项；ID 沿 SSO 段新起 201/202）
INSERT INTO `sys_config`
  (`id`,`name`,`code`,`group_code`,`content`,`is_sys`,`enabled`,`remark`,`create_time`,`create_user`,`update_time`,`update_user`,`is_deleted`)
SELECT 2099000000000000201,'口令安全开关','PWD_ENABLED','default','false',1,1,'口令安全总开关（true/false），默认关闭；开启后 PWD_CONFIG 生效','2026-12-18 00:00:00.000',1,'2026-12-18 00:00:00.000',1,0
WHERE NOT EXISTS (
  SELECT 1 FROM `sys_config` WHERE `code`='PWD_ENABLED' AND `is_deleted`=0
);

INSERT INTO `sys_config`
  (`id`,`name`,`code`,`group_code`,`content`,`is_sys`,`enabled`,`remark`,`create_time`,`create_user`,`update_time`,`update_user`,`is_deleted`)
SELECT 2099000000000000202,'口令安全配置','PWD_CONFIG','default','{"strengthEnabled":true,"minLength":8,"requiredClasses":3,"maxRepeat":5,"forbidUsername":true,"maxAgeDays":90,"warnDays":7,"historyCount":1,"failLimit":5,"lockMinutes":30,"loginPwdEnabled":true,"loginPwdExemptAccounts":[],"loginPwdExemptRoles":[]}',1,1,'口令安全配置 JSON，默认关闭，PWD_ENABLED=true 后生效','2026-12-18 00:00:00.000',1,'2026-12-18 00:00:00.000',1,0
WHERE NOT EXISTS (
  SELECT 1 FROM `sys_config` WHERE `code`='PWD_CONFIG' AND `is_deleted`=0
);

-- 4) 存量用户 pwd_update_time 一次性回填（决定项 D3：不回填则开开关即全员判「从未更换 → 已过期」；
--    默认密码账户仍会命中默认密码检测强制改密，属预期）
UPDATE `sys_user`
SET `pwd_update_time` = COALESCE(`update_time`, `create_time`, NOW())
WHERE `pwd_update_time` IS NULL;
