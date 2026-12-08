<?php
/**
 * Plugin Name: FSWordPress Google Analytics
 * Description: Google tag with Consent Mode v2 (denied until the visitor accepts), only when enabled (PLAN.md §7.10).
 */
defined( 'ABSPATH' ) || exit;

add_action( 'wp_head', static function () {
	$ga = FSWP['ga'];
	if ( empty( $ga['enabled'] ) || '' === $ga['id'] ) {
		return;
	}
	if ( ! empty( $ga['exclude_logged_in'] ) && is_user_logged_in() ) {
		return;
	}
	$id = esc_js( $ga['id'] );
	echo "<script>window.dataLayer=window.dataLayer||[];function gtag(){dataLayer.push(arguments);}\n";
	if ( 'v2' === $ga['consent_mode'] ) {
		// The cookie-consent plugin (CONSENT_PLUGIN) calls gtag('consent','update',...) on acceptance.
		echo "gtag('consent','default',{ad_storage:'denied',ad_user_data:'denied',ad_personalization:'denied',analytics_storage:'denied',wait_for_update:500});\n";
	}
	echo "gtag('js',new Date());gtag('config','{$id}');</script>\n";
	echo '<script async src="https://www.googletagmanager.com/gtag/js?id=' . esc_attr( $ga['id'] ) . '"></script>' . "\n";
}, 1 );
