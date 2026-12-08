<?php
/**
 * Plugin Name: FSWordPress SMTP
 * Description: Sends all mail through the configured provider via the smtp-forward container (PLAN.md §7.9).
 */
defined( 'ABSPATH' ) || exit;

add_action( 'phpmailer_init', static function ( $phpmailer ) {
	$smtp = FSWP['smtp'];
	$phpmailer->isSMTP();
	$phpmailer->Host       = 'smtp-forward';
	$phpmailer->Port       = 1587;
	$phpmailer->SMTPAuth   = true;
	$phpmailer->Username   = fswp_secret( 'smtp_user' );
	$phpmailer->Password   = fswp_secret( 'smtp_password' );
	$phpmailer->SMTPSecure = ( 'tls' === $smtp['encryption'] ) ? 'ssl' : 'tls';  // tls = implicit TLS (465)
	$phpmailer->SMTPAutoTLS = true;
	// The forwarder only passes bytes: verify the certificate of the real provider.
	$phpmailer->SMTPOptions = array(
		'ssl' => array(
			'peer_name'         => $smtp['host'],
			'verify_peer'       => true,
			'verify_peer_name'  => true,
			'allow_self_signed' => false,
		),
	);
	$phpmailer->Hostname = FSWP['site_domain'];
} );

add_filter( 'wp_mail_from', static function () { return FSWP['smtp']['from']; } );
add_filter( 'wp_mail_from_name', static function ( $name ) {
	return '' !== FSWP['smtp']['from_name'] ? FSWP['smtp']['from_name'] : $name;
} );
add_action( 'wp_mail_failed', static function ( $error ) {
	error_log( 'fswp-smtp: mail failed: ' . $error->get_error_message() );
} );
