import 'package:flutter/widgets.dart';

/// Stable keys for integration / CI driver tests (locale-independent).
abstract final class FlightVisTestKeys {
  static const appLoading = ValueKey<String>('flightvis_app_loading');
  static const hub = ValueKey<String>('flightvis_hub');
  static const hubSignIn = ValueKey<String>('flightvis_hub_sign_in');
  static const hubLiveMap = ValueKey<String>('flightvis_hub_live_map');
  static const hubStartFlight = ValueKey<String>('flightvis_hub_start_flight');
  static const hubLocalFlights = ValueKey<String>(
    'flightvis_hub_local_flights',
  );
  static const hubUpdates = ValueKey<String>('flightvis_hub_updates');
  static const hubVersionFooter = ValueKey<String>(
    'flightvis_hub_version_footer',
  );
  static const hubSessionExpiredBanner = ValueKey<String>(
    'flightvis_hub_session_expired',
  );
  static const hubClubUnavailableBanner = ValueKey<String>(
    'flightvis_hub_club_unavailable',
  );
  static const hubStartError = ValueKey<String>('flightvis_hub_start_error');
  static const hubCheckIn = ValueKey<String>('flightvis_hub_check_in');
  static const checkinScreen = ValueKey<String>('flightvis_checkin_screen');
  static const hubFlightDetails = ValueKey<String>(
    'flightvis_hub_flight_details',
  );
  static const permissionsScreen = ValueKey<String>('flightvis_permissions');
  static const permissionsPrimary = ValueKey<String>(
    'flightvis_permissions_primary',
  );
  static const permissionsStepIndicator = ValueKey<String>(
    'flightvis_permissions_step',
  );
  static const permissionsDeniedMessage = ValueKey<String>(
    'flightvis_permissions_denied',
  );
  static const permissionsOpenSettings = ValueKey<String>(
    'flightvis_permissions_open_settings',
  );
  static const permissionsSkip = ValueKey<String>('flightvis_permissions_skip');
  static const permissionWarningCard = ValueKey<String>(
    'flightvis_permission_warning_card',
  );
  static const permissionWarningFix = ValueKey<String>(
    'flightvis_permission_warning_fix',
  );
  static const permissionWarningHint = ValueKey<String>(
    'flightvis_permission_warning_hint',
  );
  static const loginGuest = ValueKey<String>('flightvis_login_guest');
  static const loginRegister = ValueKey<String>('flightvis_login_register');
  static const loginRegisterNote = ValueKey<String>(
    'flightvis_login_register_note',
  );
  static const checkinContinue = ValueKey<String>('flightvis_checkin_continue');
  static const checkinManualEntry = ValueKey<String>(
    'flightvis_checkin_manual_entry',
  );
  static const checkinPasteField = ValueKey<String>(
    'flightvis_checkin_paste_field',
  );
  static const checkinPasteSubmit = ValueKey<String>(
    'flightvis_checkin_paste_submit',
  );
  static const tailPicker = ValueKey<String>('flightvis_tail_picker');
  static const tailStart = ValueKey<String>('flightvis_tail_start');
  static const trackingScreen = ValueKey<String>('flightvis_tracking');
  static const trackingStop = ValueKey<String>('flightvis_tracking_stop');
  static const trackingStopCancel = ValueKey<String>(
    'flightvis_tracking_stop_cancel',
  );
  static const trackingStopConfirm = ValueKey<String>(
    'flightvis_tracking_stop_confirm',
  );
  static const trailChips = ValueKey<String>('flightvis_trail_chips');
  static const trailChipClubDefault = ValueKey<String>(
    'flightvis_trail_chip_default',
  );
  static const trackingMap = ValueKey<String>('flightvis_tracking_map');
  static const mapLayerMine = ValueKey<String>('flightvis_map_layer_mine');
  static const mapLayerClub = ValueKey<String>('flightvis_map_layer_club');
  static const mapLayerPublic = ValueKey<String>('flightvis_map_layer_public');
  static const mapPublicRadiusButton = ValueKey<String>(
    'flightvis_map_public_radius',
  );
  static const mapPublicWaitingPosition = ValueKey<String>(
    'flightvis_map_public_waiting_position',
  );
  static const mapFollowToggle = ValueKey<String>(
    'flightvis_map_follow_toggle',
  );
  static const mapZoomIn = ValueKey<String>('flightvis_map_zoom_in');
  static const mapZoomOut = ValueKey<String>('flightvis_map_zoom_out');
  static const mapAttribution = ValueKey<String>('flightvis_map_attribution');
  static const mapSessionExpiredBanner = ValueKey<String>(
    'flightvis_map_session_expired',
  );
  static const mapSessionExpiredSignIn = ValueKey<String>(
    'flightvis_map_session_expired_sign_in',
  );
  static const mapPollStatusError = ValueKey<String>(
    'flightvis_map_poll_status_error',
  );
  static const mapClubDisabledHint = ValueKey<String>(
    'flightvis_map_club_disabled_hint',
  );
  static const mapViewToggle = ValueKey<String>('flightvis_map_view_toggle');
  static const mapViewToggle2d = ValueKey<String>(
    'flightvis_map_view_toggle_2d',
  );
  static const mapViewToggle3d = ValueKey<String>(
    'flightvis_map_view_toggle_3d',
  );
  static const mapGlobeView = ValueKey<String>('flightvis_map_globe_view');
  static const map3dFollow = ValueKey<String>('flightvis_map_3d_follow');
  static const map3dRecenter = ValueKey<String>('flightvis_map_3d_recenter');
  static const map3dFallbackNotice = ValueKey<String>(
    'flightvis_map_3d_fallback_notice',
  );
  static const liveMapScreen = ValueKey<String>('flightvis_live_map_screen');
  static const localFlightStartDialog = ValueKey<String>(
    'flightvis_local_flight_start_dialog',
  );
  static const localFlightTailField = ValueKey<String>(
    'flightvis_local_flight_tail_field',
  );
  static const localFlightConfirmStart = ValueKey<String>(
    'flightvis_local_flight_confirm_start',
  );
  static const localFlightScreen = ValueKey<String>(
    'flightvis_local_flight_screen',
  );
  static const localFlightNoClubNote = ValueKey<String>(
    'flightvis_local_flight_no_club_note',
  );
  static const localFlightStop = ValueKey<String>(
    'flightvis_local_flight_stop',
  );
  static const localFlightBeginRecording = ValueKey<String>(
    'flightvis_local_flight_begin_recording',
  );
  static const localFlightLeaveIdle = ValueKey<String>(
    'flightvis_local_flight_leave_idle',
  );
  static const localFlightStopConfirm = ValueKey<String>(
    'flightvis_local_flight_stop_confirm',
  );
  static const localFlightsListScreen = ValueKey<String>(
    'flightvis_local_flights_list',
  );
  static const localFlightsGuestBanner = ValueKey<String>(
    'flightvis_local_flights_guest_banner',
  );
  static const localFlightsGuestDialog = ValueKey<String>(
    'flightvis_local_flights_guest_dialog',
  );
  static const localFlightsMoveToAccount = ValueKey<String>(
    'flightvis_local_flights_move_to_account',
  );
  static const localFlightsKeepOnPhone = ValueKey<String>(
    'flightvis_local_flights_keep_on_phone',
  );
  static const localFlightsLegacyDialog = ValueKey<String>(
    'flightvis_local_flights_legacy_dialog',
  );
  static const localFlightsLegacyBanner = ValueKey<String>(
    'flightvis_local_flights_legacy_banner',
  );
  static const localFlightsLegacyAdopt = ValueKey<String>(
    'flightvis_local_flights_legacy_adopt',
  );
  static const localFlightsLegacyDelete = ValueKey<String>(
    'flightvis_local_flights_legacy_delete',
  );
  static const localFlightsLegacyDeleteConfirmDialog = ValueKey<String>(
    'flightvis_local_flights_legacy_delete_confirm_dialog',
  );
  static const localFlightsLegacyDeleteConfirm = ValueKey<String>(
    'flightvis_local_flights_legacy_delete_confirm',
  );
  static const localFlightDeleteDialog = ValueKey<String>(
    'flightvis_local_flight_delete_dialog',
  );
  static const localFlightDeleteConfirm = ValueKey<String>(
    'flightvis_local_flight_delete_confirm',
  );
  static const hubModePicker = ValueKey<String>('flightvis_hub_mode_picker');
  static const hubModeClub = ValueKey<String>('flightvis_hub_mode_club');
  static const hubModePersonal = ValueKey<String>(
    'flightvis_hub_mode_personal',
  );
  static const hubClubSwitchButton = ValueKey<String>(
    'flightvis_hub_club_switch',
  );
  static const hubLocalRecordAction = ValueKey<String>(
    'flightvis_hub_local_record_action',
  );
  static const hubMagicStatusBanner = ValueKey<String>(
    'flightvis_hub_magic_status_banner',
  );
  static const personalFlightScreen = ValueKey<String>(
    'flightvis_personal_flight_screen',
  );
  static const personalFlightTailField = ValueKey<String>(
    'flightvis_personal_flight_tail_field',
  );
  static const personalFlightStart = ValueKey<String>(
    'flightvis_personal_flight_start',
  );
  static const loginSignupDialog = ValueKey<String>(
    'flightvis_login_signup_dialog',
  );
  static const loginSignupEmail = ValueKey<String>(
    'flightvis_login_signup_email',
  );
  static const loginSignupPassword = ValueKey<String>(
    'flightvis_login_signup_password',
  );
  static const loginSignupSubmit = ValueKey<String>(
    'flightvis_login_signup_submit',
  );
  static const loginForgotPassword = ValueKey<String>(
    'flightvis_login_forgot_password',
  );
  static const trackingQueueBanner = ValueKey<String>(
    'flightvis_tracking_queue_banner',
  );
  static const trackingRateLimitBanner = ValueKey<String>(
    'flightvis_tracking_rate_limit_banner',
  );
  static const trackingSendingPending = ValueKey<String>(
    'flightvis_tracking_sending_pending',
  );
  static const magicLinkConfirmDialog = ValueKey<String>(
    'flightvis_magic_link_confirm_dialog',
  );
  static const magicLinkConfirmCancel = ValueKey<String>(
    'flightvis_magic_link_confirm_cancel',
  );
  static const magicLinkConfirmProceed = ValueKey<String>(
    'flightvis_magic_link_confirm_proceed',
  );
  static const magicLinkIdentityDialog = ValueKey<String>(
    'flightvis_magic_link_identity_dialog',
  );
  static const magicLinkIdentityNotMe = ValueKey<String>(
    'flightvis_magic_link_identity_not_me',
  );
  static const magicLinkIdentityContinue = ValueKey<String>(
    'flightvis_magic_link_identity_continue',
  );
  static const magicLinkRequestNew = ValueKey<String>(
    'flightvis_magic_link_request_new',
  );
  static const globeExternalLinkDialog = ValueKey<String>(
    'flightvis_globe_external_link_dialog',
  );
  static const globeExternalLinkOpen = ValueKey<String>(
    'flightvis_globe_external_link_open',
  );

  static ValueKey<String> clubPickerOption(String membershipId) =>
      ValueKey<String>('flightvis_club_option_$membershipId');

  static ValueKey<String> localFlightDelete(String id) =>
      ValueKey<String>('flightvis_local_flight_delete_$id');

  static ValueKey<String> localFlightReplay(String id) =>
      ValueKey<String>('flightvis_local_flight_replay_$id');

  static ValueKey<String> localFlightItemMenu(String id) =>
      ValueKey<String>('flightvis_local_flight_item_menu_$id');

  static const localFlightExportGpx = ValueKey<String>(
    'flightvis_local_flight_export_gpx',
  );

  static const localFlightExportShare = ValueKey<String>(
    'flightvis_local_flight_export_share',
  );

  static const localFlightExportSave = ValueKey<String>(
    'flightvis_local_flight_export_save',
  );

  static ValueKey<String> mapPublicRadiusOption(int km) =>
      ValueKey<String>('flightvis_map_public_radius_$km');

  static ValueKey<String> trailChip(int? minutes) => ValueKey<String>(
    minutes == null
        ? 'flightvis_trail_chip_default'
        : 'flightvis_trail_chip_$minutes',
  );

  static const distressButton = ValueKey<String>('flightvis_distress_button');
  static const distressHoldProgress = ValueKey<String>(
    'flightvis_distress_hold_progress',
  );
  static const distressSosLabel = ValueKey<String>(
    'flightvis_distress_sos_label',
  );
  static const distressSignedOutNotice = ValueKey<String>(
    'flightvis_distress_signed_out',
  );
  static const distressDisclaimerText = ValueKey<String>(
    'flightvis_distress_disclaimer',
  );
  static const distressConfirmDisclaimer = ValueKey<String>(
    'flightvis_distress_confirm_disclaimer',
  );
  static const distressConfirmRaise = ValueKey<String>(
    'flightvis_distress_confirm_raise',
  );
  static const distressConfirmCancel = ValueKey<String>(
    'flightvis_distress_confirm_cancel',
  );
  static const distressFirstUseDisclaimer = ValueKey<String>(
    'flightvis_distress_first_use_disclaimer',
  );
  static const distressFirstUseAck = ValueKey<String>(
    'flightvis_distress_first_use_ack',
  );
  static const distressActiveBanner = ValueKey<String>(
    'flightvis_distress_active_banner',
  );
  static const distressCancellingBanner = ValueKey<String>(
    'flightvis_distress_cancelling_banner',
  );
  static const distressCancellingStatus = ValueKey<String>(
    'flightvis_distress_cancelling_status',
  );
  static const distressSendStatus = ValueKey<String>(
    'flightvis_distress_send_status',
  );
  static const distressCancelButton = ValueKey<String>(
    'flightvis_distress_cancel_button',
  );
  static const distressCancelDialogConfirm = ValueKey<String>(
    'flightvis_distress_cancel_dialog_confirm',
  );
  static const distressCancelDialogDismiss = ValueKey<String>(
    'flightvis_distress_cancel_dialog_dismiss',
  );
  static const distressFailureBanner = ValueKey<String>(
    'flightvis_distress_failure_banner',
  );
  static const distressFailureReason = ValueKey<String>(
    'flightvis_distress_failure_reason',
  );
  static const distressFailureEmergencyLine = ValueKey<String>(
    'flightvis_distress_failure_emergency',
  );
  static const distressFailureDismiss = ValueKey<String>(
    'flightvis_distress_failure_dismiss',
  );
  static const importGpxButton = ValueKey<String>('flightvis_import_gpx');
  static const importGpxGuestDialog = ValueKey<String>(
    'flightvis_import_gpx_guest',
  );
  static const importGpxGuestSignIn = ValueKey<String>(
    'flightvis_import_gpx_guest_sign_in',
  );
  static const importGpxProgress = ValueKey<String>(
    'flightvis_import_gpx_progress',
  );
  static const importGpxResult = ValueKey<String>(
    'flightvis_import_gpx_result',
  );
  static const importGpxOpenLibrary = ValueKey<String>(
    'flightvis_import_gpx_open_library',
  );

  static const flightReadout = ValueKey<String>('flightvis_flight_readout');
  static const flightReadoutClock = ValueKey<String>(
    'flightvis_flight_readout_clock',
  );
  static const flightReadoutElapsed = ValueKey<String>(
    'flightvis_flight_readout_elapsed',
  );
  static const flightReadoutGroundSpeed = ValueKey<String>(
    'flightvis_flight_readout_gs',
  );
  static const flightReadoutVerticalSpeed = ValueKey<String>(
    'flightvis_flight_readout_vs',
  );
  static const flightReadoutAltitude = ValueKey<String>(
    'flightvis_flight_readout_alt',
  );
  static const replayScreen = ValueKey<String>('flightvis_replay_screen');
  static const replayControls = ValueKey<String>('flightvis_replay_controls');
  static const replayPlayPause = ValueKey<String>(
    'flightvis_replay_play_pause',
  );
  static const replaySkipBack10 = ValueKey<String>(
    'flightvis_replay_skip_back_10',
  );
  static const replaySkipForward10 = ValueKey<String>(
    'flightvis_replay_skip_forward_10',
  );
  static const replaySkipBack60 = ValueKey<String>(
    'flightvis_replay_skip_back_60',
  );
  static const replaySkipForward60 = ValueKey<String>(
    'flightvis_replay_skip_forward_60',
  );
  static const replayScrub = ValueKey<String>('flightvis_replay_scrub');
  static const replayProgress = ValueKey<String>('flightvis_replay_progress');
  static const replayTerrainNotice = ValueKey<String>(
    'flightvis_replay_terrain_notice',
  );
  static const replayAircraft = ValueKey<String>('flightvis_replay_aircraft');
  static const replayScreenshot = ValueKey<String>(
    'flightvis_replay_screenshot',
  );

  static ValueKey<String> replaySpeed(int factor) =>
      ValueKey<String>('flightvis_replay_speed_$factor');
}
