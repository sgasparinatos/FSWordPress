<?php
/**
 * FSWordPress wp-config.php (PLAN.md §7.3). Baked into the read-only image.
 * Settings: /etc/fswp/wp-settings.json (written by fswp.sh, no credentials).
 * Credentials: /run/secrets/* (Compose secrets).
 */

function fswp_secret( $name ) {
	$file = '/run/secrets/' . $name;
	return is_readable( $file ) ? trim( (string) file_get_contents( $file ) ) : '';
}

$fswp = json_decode( (string) @file_get_contents( '/etc/fswp/wp-settings.json' ), true );
if ( ! is_array( $fswp ) ) {
	http_response_code( 500 );
	exit( 'FSWordPress: settings file missing or invalid.' );
}
define( 'FSWP', $fswp );

// Database
define( 'DB_NAME', $fswp['db_name'] );
define( 'DB_USER', $fswp['db_user'] );
define( 'DB_PASSWORD', fswp_secret( 'db_password' ) );
define( 'DB_HOST', 'mysql' );
define( 'DB_CHARSET', 'utf8mb4' );
define( 'DB_COLLATE', '' );
$table_prefix = $fswp['table_prefix'];

// Keys and salts (one KEY=value per line)
foreach ( (array) @file( '/run/secrets/wp_salts', FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES ) as $fswp_line ) {
	$fswp_kv = explode( '=', $fswp_line, 2 );
	if ( 2 === count( $fswp_kv ) && ! defined( $fswp_kv[0] ) ) {
		define( $fswp_kv[0], $fswp_kv[1] );
	}
}

// Behind Cloudflare -> cloudflared -> waf -> nginx: trust the forwarded scheme,
// otherwise the site redirects forever (PLAN.md §7.3).
if ( isset( $_SERVER['HTTP_X_FORWARDED_PROTO'] ) && 'https' === $_SERVER['HTTP_X_FORWARDED_PROTO'] ) {
	$_SERVER['HTTPS'] = 'on';
}
define( 'WP_HOME', 'https://' . $fswp['site_domain'] );
define( 'WP_SITEURL', 'https://' . $fswp['site_domain'] );
define( 'WP_ENVIRONMENT_TYPE', $fswp['environment'] );

// Files: core is read-only; plugins/themes are writable only while unlocked (§8)
define( 'FS_METHOD', 'direct' );
define( 'DISALLOW_FILE_EDIT', true );
define( 'WP_AUTO_UPDATE_CORE', false );
define( 'FORCE_SSL_ADMIN', true );
define( 'WP_POST_REVISIONS', 20 );
define( 'WP_DEBUG', false );
define( 'WP_DEBUG_DISPLAY', false );
define( 'DISABLE_WP_CRON', 'worker' === $fswp['cron_mode'] );

// Outbound HTTP only through the egress proxy and only to allow-listed hosts (§7.12)
define( 'WP_PROXY_HOST', 'egress-proxy' );
define( 'WP_PROXY_PORT', '3128' );
define( 'WP_PROXY_BYPASS_HOSTS', 'localhost' );
define( 'WP_HTTP_BLOCK_EXTERNAL', true );
define( 'WP_ACCESSIBLE_HOSTS', $fswp['accessible_hosts'] );

// Redis object cache (optional, §7.7)
if ( ! empty( $fswp['redis_enabled'] ) ) {
	define( 'WP_REDIS_CLIENT', 'phpredis' );
	define( 'WP_REDIS_HOST', 'redis' );
	define( 'WP_REDIS_PORT', 6379 );
	define( 'WP_REDIS_PASSWORD', array( $fswp['redis_user'], fswp_secret( 'redis_password' ) ) );
	define( 'WP_REDIS_PREFIX', $fswp['service'] . ':' );
	define( 'WP_CACHE_KEY_SALT', $fswp['service'] . ':' );
	define( 'WP_REDIS_TIMEOUT', 1 );
	define( 'WP_REDIS_READ_TIMEOUT', 1 );
} else {
	define( 'WP_REDIS_DISABLED', true );
}

if ( ! defined( 'ABSPATH' ) ) {
	define( 'ABSPATH', __DIR__ . '/' );
}
require_once ABSPATH . 'wp-settings.php';
