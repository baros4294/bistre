import '../audio/wave59_audio_accessibility_scrubbing_test.dart' as s36;
import '../chat/chat_composer_inputs_test.dart' as s05;
import '../chat/chat_metrics_grounding_test.dart' as s04;
import '../chat/chat_voice_media_test.dart' as s03;
import '../chat/passage_overflow_popover_test.dart' as s17;
import '../chat/wave10_banners_popover_composer_test.dart' as s18;
import '../chat/wave13_reading_stream_test.dart' as s19;
import '../chat/wave15_voice_attachments_toasts_motion_test.dart' as s20;
import '../chat/wave19_stream_code_recovery_motion_test.dart' as s23;
import '../chat/wave35_attachment_lightbox_vsync_test.dart' as s29;
import '../chat/wave38_voice_waveform_dictation_test.dart' as s30;
import '../chat/wave44_chat_reading_stream_vsync_test.dart' as s34;
import '../chat/wave47_composer_dock_attachments_popover_test.dart' as s32;
import '../chat/wave63_streaming_timeline_scroll_test.dart' as s37;
import '../chat/wave64_attachments_lightbox_context_ring_test.dart' as s38;
import '../chat/wave66_branch_compare_export_test.dart' as s39;
import '../design/alignment_primitives_vertical_rows_test.dart' as s48;
import '../design/bidi_primitives_overlays_test.dart' as s13;
import '../design/demo_pointer_overlay_test.dart' as s26;
import '../design/design_invariants_test.dart' as s02;
import '../design/final_visual_audit_regression_test.dart' as s47;
import '../design/live_status_announcer_suite.dart' as s14;
import '../design/modals_popovers_context_ring_layout_test.dart' as s43;
import '../design/onboarding_empty_error_toast_layout_test.dart' as s45;
import '../design/primitive_semantics_test.dart' as s10;
import '../design/sibling_action_row_semantics_test.dart' as s11;
import '../design/sidebar_assistant_search_alignment_test.dart' as s46;
import '../design/wave26_empty_loading_craft_test.dart' as s27;
import '../design/wave39_model_provider_selector_test.dart' as s31;
import '../design/workspace_control_alignment_test.dart' as s44;
import '../markdown/markdown_edge_cases_test.dart' as s01;
import '../markdown/markdown_preprocessing_semantics_test.dart' as s16;
import '../markdown/wave24_editorial_markdown_test.dart' as s25;
import '../search/inline_find_global_test.dart' as s15;
import '../search/search_fuzzy_test.dart' as s06;
import '../search/wave29_editorial_search_test.dart' as s28;
import '../search/wave49_search_typography_test.dart' as s33;
import '../search/wave71_editorial_search_pins_taxonomy_test.dart' as s41;
import '../settings/settings_mcp_dirty_test.dart' as s09;
import '../settings/settings_ota_updates_test.dart' as s08;
import '../settings/settings_providers_status_test.dart' as s12;
import '../settings/wave17_settings_studio_vsync_test.dart' as s22;
import '../settings/wave67_settings_providers_mcp_workspace_test.dart' as s40;
import '../settings/wave72_settings_appearance_safety_data_test.dart' as s42;
import '../shell/shell_lifecycle_threads_test.dart' as s07;
import '../shell/wave16_drawer_shell_onboarding_vsync_test.dart' as s21;
import '../shell/wave21_onboarding_redesign_test.dart' as s24;
import '../shell/wave45_onboarding_welcome_redesign_test.dart' as s35;
import 'shard_harness.dart';

/// Balanced Flutter test shard 2 (9 suites, lightweight warmup first).
const List<ShardSuite> shard2Suites = <ShardSuite>[
  ShardSuite('markdown/markdown_edge_cases_test.dart', s01.main),
  ShardSuite('design/design_invariants_test.dart', s02.main),
  ShardSuite('chat/chat_voice_media_test.dart', s03.main),
  ShardSuite('chat/chat_metrics_grounding_test.dart', s04.main),
  ShardSuite('chat/chat_composer_inputs_test.dart', s05.main),
  ShardSuite('search/search_fuzzy_test.dart', s06.main),
  ShardSuite('shell/shell_lifecycle_threads_test.dart', s07.main),
  ShardSuite('settings/settings_ota_updates_test.dart', s08.main),
  ShardSuite('settings/settings_mcp_dirty_test.dart', s09.main),
  ShardSuite('design/primitive_semantics_test.dart', s10.main),
  ShardSuite('design/sibling_action_row_semantics_test.dart', s11.main),
  ShardSuite('settings/settings_providers_status_test.dart', s12.main),
  ShardSuite('design/bidi_primitives_overlays_test.dart', s13.main),
  ShardSuite('design/live_status_announcer_suite.dart', s14.main),
  ShardSuite('search/inline_find_global_test.dart', s15.main),
  ShardSuite('markdown/markdown_preprocessing_semantics_test.dart', s16.main),
  ShardSuite('chat/passage_overflow_popover_test.dart', s17.main),
  ShardSuite('chat/wave10_banners_popover_composer_test.dart', s18.main),
  ShardSuite('chat/wave13_reading_stream_test.dart', s19.main),
  ShardSuite('chat/wave15_voice_attachments_toasts_motion_test.dart', s20.main),
  ShardSuite('shell/wave16_drawer_shell_onboarding_vsync_test.dart', s21.main),
  ShardSuite('settings/wave17_settings_studio_vsync_test.dart', s22.main),
  ShardSuite('chat/wave19_stream_code_recovery_motion_test.dart', s23.main),
  ShardSuite('shell/wave21_onboarding_redesign_test.dart', s24.main),
  ShardSuite('markdown/wave24_editorial_markdown_test.dart', s25.main),
  ShardSuite('design/demo_pointer_overlay_test.dart', s26.main),
  ShardSuite('design/wave26_empty_loading_craft_test.dart', s27.main),
  ShardSuite('search/wave29_editorial_search_test.dart', s28.main),
  ShardSuite('chat/wave35_attachment_lightbox_vsync_test.dart', s29.main),
  ShardSuite('chat/wave38_voice_waveform_dictation_test.dart', s30.main),
  ShardSuite('design/wave39_model_provider_selector_test.dart', s31.main),
  ShardSuite(
    'chat/wave47_composer_dock_attachments_popover_test.dart',
    s32.main,
  ),
  ShardSuite('search/wave49_search_typography_test.dart', s33.main),
  ShardSuite('chat/wave44_chat_reading_stream_vsync_test.dart', s34.main),
  ShardSuite('shell/wave45_onboarding_welcome_redesign_test.dart', s35.main),
  ShardSuite('audio/wave59_audio_accessibility_scrubbing_test.dart', s36.main),
  ShardSuite('chat/wave63_streaming_timeline_scroll_test.dart', s37.main),
  ShardSuite(
    'chat/wave64_attachments_lightbox_context_ring_test.dart',
    s38.main,
  ),
  ShardSuite('chat/wave66_branch_compare_export_test.dart', s39.main),
  ShardSuite(
    'settings/wave67_settings_providers_mcp_workspace_test.dart',
    s40.main,
  ),
  ShardSuite(
    'search/wave71_editorial_search_pins_taxonomy_test.dart',
    s41.main,
  ),
  ShardSuite(
    'settings/wave72_settings_appearance_safety_data_test.dart',
    s42.main,
  ),
  ShardSuite('design/modals_popovers_context_ring_layout_test.dart', s43.main),
  ShardSuite('design/workspace_control_alignment_test.dart', s44.main),
  ShardSuite('design/onboarding_empty_error_toast_layout_test.dart', s45.main),
  ShardSuite('design/sidebar_assistant_search_alignment_test.dart', s46.main),
  ShardSuite('design/final_visual_audit_regression_test.dart', s47.main),
  ShardSuite('design/alignment_primitives_vertical_rows_test.dart', s48.main),
];

void main() => runShard(shard2Suites);
