<?php
/**
 * Plugin Name: FSWordPress Turnstile
 * Description: Cloudflare Turnstile on login, lost-password, registration and comment forms; fails closed (PLAN.md §7.3).
 */
defined( 'ABSPATH' ) || exit;

if ( empty( FSWP['turnstile']['enabled'] ) || '' === FSWP['turnstile']['site_key'] ) {
	return;
}

define( 'FSWP_TURNSTILE_SITE_KEY', FSWP['turnstile']['site_key'] );   // for other plugins' integrations

function fswp_turnstile_widget() {
	echo '<div class="cf-turnstile" data-sitekey="' . esc_attr( FSWP_TURNSTILE_SITE_KEY ) . '" style="margin-bottom:12px"></div>';
	echo '<script src="https://challenges.cloudflare.com/turnstile/v0/api.js" async defer></script>';
}

/** True if the posted token is valid. Fails closed: no answer from Cloudflare = rejected. */
function fswp_turnstile_ok() {
	$token = isset( $_POST['cf-turnstile-response'] ) ? sanitize_text_field( wp_unslash( $_POST['cf-turnstile-response'] ) ) : '';
	if ( '' === $token ) {
		return false;
	}
	$response = wp_remote_post( 'https://challenges.cloudflare.com/turnstile/v0/siteverify', array(
		'timeout' => 10,
		'body'    => array(
			'secret'   => fswp_secret( 'turnstile_secret' ),
			'response' => $token,
			'remoteip' => isset( $_SERVER['REMOTE_ADDR'] ) ? $_SERVER['REMOTE_ADDR'] : '',
		),
	) );
	if ( is_wp_error( $response ) ) {
		error_log( 'fswp-turnstile: verification request failed: ' . $response->get_error_message() );
		return false;
	}
	$body = json_decode( wp_remote_retrieve_body( $response ), true );
	return is_array( $body ) && ! empty( $body['success'] );
}

function fswp_turnstile_error() {
	return new WP_Error( 'fswp_turnstile', __( 'Please confirm you are human and try again.' ) );
}

// Login (skip for wp-cli, cron and XML-RPC/REST requests without a form)
add_action( 'login_form', 'fswp_turnstile_widget' );
add_filter( 'authenticate', static function ( $user ) {
	if ( ( defined( 'WP_CLI' ) && WP_CLI ) || 'POST' !== ( $_SERVER['REQUEST_METHOD'] ?? '' ) || empty( $_POST['log'] ) ) {
		return $user;
	}
	return fswp_turnstile_ok() ? $user : fswp_turnstile_error();
}, 21 );

// Lost password
add_action( 'lostpassword_form', 'fswp_turnstile_widget' );
add_action( 'lostpassword_post', static function ( $errors ) {
	if ( ! fswp_turnstile_ok() ) {
		$errors->add( 'fswp_turnstile', __( 'Please confirm you are human and try again.' ) );
	}
} );

// Registration
add_action( 'register_form', 'fswp_turnstile_widget' );
add_filter( 'registration_errors', static function ( $errors ) {
	if ( ! fswp_turnstile_ok() ) {
		$errors->add( 'fswp_turnstile', __( 'Please confirm you are human and try again.' ) );
	}
	return $errors;
} );

// Comments (logged-in users are trusted)
add_action( 'comment_form_after_fields', 'fswp_turnstile_widget' );
add_filter( 'preprocess_comment', static function ( $comment ) {
	if ( ! is_user_logged_in() && ! fswp_turnstile_ok() ) {
		wp_die( esc_html__( 'Please confirm you are human and try again.' ), '', array( 'response' => 403, 'back_link' => true ) );
	}
	return $comment;
} );
