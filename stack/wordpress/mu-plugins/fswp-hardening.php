<?php
/**
 * Plugin Name: FSWordPress hardening
 * Description: User enumeration, XML-RPC, application passwords, version leaks, auto-updates, enforced 2FA (PLAN.md §7.3, §7.5).
 */
defined( 'ABSPATH' ) || exit;

// Plugins and themes are locked read-only; updates go through `fswpctl plugins update` (§8).
add_filter( 'auto_update_plugin', '__return_false' );
add_filter( 'auto_update_theme', '__return_false' );

// XML-RPC and application passwords only when switched on in the settings.
if ( empty( FSWP['xmlrpc'] ) ) {
	add_filter( 'xmlrpc_enabled', '__return_false' );
	add_filter( 'xmlrpc_methods', '__return_empty_array' );
}
if ( empty( FSWP['app_passwords'] ) ) {
	add_filter( 'wp_is_application_passwords_available', '__return_false' );
}

// No version number in pages and feeds.
remove_action( 'wp_head', 'wp_generator' );
add_filter( 'the_generator', '__return_empty_string' );

// User enumeration: /?author=N and the users REST endpoint for anonymous visitors.
add_action( 'template_redirect', static function () {
	if ( ! is_user_logged_in() && ( isset( $_GET['author'] ) || is_author() ) ) {
		wp_safe_redirect( home_url( '/' ), 301 );
		exit;
	}
} );
add_filter( 'rest_endpoints', static function ( $endpoints ) {
	if ( ! is_user_logged_in() ) {
		unset( $endpoints['/wp/v2/users'], $endpoints['/wp/v2/users/(?P<id>[\d]+)'] );
	}
	return $endpoints;
} );
add_filter( 'login_errors', static function () { return __( 'Login failed.' ); } );

// Enforced 2FA for the roles in WP_2FA_REQUIRED (with the Two-Factor plugin).
// Users without a second factor can only reach their profile page until they set one up.
add_action( 'admin_init', static function () {
	$roles = FSWP['twofa_roles'];
	if ( empty( $roles ) || ! class_exists( 'Two_Factor_Core' ) || wp_doing_ajax() ) {
		return;
	}
	$user = wp_get_current_user();
	if ( ! array_intersect( $roles, (array) $user->roles ) || Two_Factor_Core::is_user_using_two_factor( $user->ID ) ) {
		return;
	}
	global $pagenow;
	if ( 'profile.php' !== $pagenow ) {
		wp_safe_redirect( admin_url( 'profile.php#two-factor-options' ) );
		exit;
	}
} );
add_action( 'admin_notices', static function () {
	$roles = FSWP['twofa_roles'];
	if ( empty( $roles ) || ! class_exists( 'Two_Factor_Core' ) ) {
		return;
	}
	$user = wp_get_current_user();
	if ( array_intersect( $roles, (array) $user->roles ) && ! Two_Factor_Core::is_user_using_two_factor( $user->ID ) ) {
		echo '<div class="notice notice-error"><p><strong>Two-factor login is required for your role.</strong> Set up a second factor below to use the rest of the dashboard.</p></div>';
	}
} );
