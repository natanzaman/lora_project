# Draft 10 edge cases (meshkit-spec-adversary, design D1)

Scope: the Draft 10 text of spec/PROTOCOL.md (brief docs/briefs/design-d1-agents.md section 1). "Covered" means a file in spec/vectors/ already checks it. Proposal files are in this folder. Finding ids (A1...) refer to the report. Values marked TO_GENERATE need AES/HKDF (this agent had no shell); the generator fills them.

Totals: 227 cases; 9 covered, 218 not covered (184 proposed vector cases, 34 behaviour/timing cases for the checklist).

## Already covered (9)

| Case | Covered | Where |
| --- | --- | --- |
| Personal key derivation (channelPSK, envelopeKey, keyId, name) = crew derivation | yes | crew_key.json |
| Seal/Open with a personal key (role-agnostic, section 7 Draft 10) | yes | envelope.json |
| key_id 0 omitted on the wire opens (single key) | yes | envelope.json |
| Node plan built from the personal key | yes | node_config.json plan/diff |
| Personal-channel match and connect removal | yes | node_config.json connect |
| Send gate with the personal key (format has no sealing-key input, so "whichever key sealed" holds by construction) | yes | node_config.json send_gate |
| Send gate refusal order unchanged | yes | node_config.json send_gate |
| Crew invite decoder unchanged | yes | qr.json |
| Replay window unchanged | yes | replay.json |

## Proposed vector cases (184, all not covered)

| Cases | Covered | Proposal file |
| --- | --- | --- |
| person.encode (7): simple, uid_reserved_chars_escaped, uid_unreserved_kept, uid_64_bytes_name_32_bytes, unicode_uid_and_name, key_id_zero, uid_c1_control_escaped | no | proposed_person.json |
| person.decode_ok (17): decode_simple, params_reordered, uppercase_key_id, unknown_param_ignored, uppercase_U_is_unknown, uid_lowercase_escape, uid_plus_is_literal_plus, uid_raw_space, uid_raw_non_ascii, uid_raw_slash_and_question_mark, uid_64_bytes_two_byte_chars, uid_c1_control_allowed, uid_noncharacter_allowed, uid_leading_bom_kept, uid_percent_25_not_double_decoded, uid_equal_to_display_name, decode_key_id_zero | no | proposed_person.json |
| person.decode_errors, scheme and split (12): crew_invite_is_bad_scheme, crew_invite_with_u_is_bad_scheme, scheme_friends_plural, scheme_no_question_mark, authority_uppercase, missing_u, missing_n, percent_encoded_u_name_is_not_u, fragment_beats_missing_u, duplicate_u, raw_equals_in_u, trailing_ampersand | no | proposed_person.json |
| person.decode_errors, check order (7): missing_u_beats_bad_version, version_2, bad_key_beats_bad_uid, key_id_mismatch_beats_bad_uid, id_malformed_beats_bad_uid, bad_name_beats_bad_uid, display_name_33_bytes | no | proposed_person.json |
| person.decode_errors, uid limits and encoding (16): uid_empty, uid_65_bytes, uid_33_two_byte_chars_66_bytes, uid_escaped_nul, uid_raw_tab, uid_escaped_delete, uid_trailing_escaped_newline, uid_bad_escape_zz, uid_truncated_escape, uid_lone_percent_end, uid_invalid_utf8_ff, uid_overlong_encoding, uid_surrogate_escape, uid_above_10ffff, uid_truncated_sequence, key_id_zero_wrong_id | no | proposed_person.json |
| qr additions (3): crew_invite_with_extra_u_param (ok), friend_invite_is_bad_scheme, friend_authority_without_u_is_bad_scheme | no | proposed_qr_additions.json |
| channel.hash (7): longfast_public_default, empty_name_empty_psk, empty_name_not_substituted (A21), one_byte_psk_not_expanded (A21), non_ascii_name_bytes, hash_255, key1_channel | no | proposed_channel.json |
| channel.key_hash (5): key1, all_zero_key, key_id_zero_name_zero_padded, key2 (TO_GENERATE), key_id_two_leading_zero_bytes (TO_GENERATE) | no | proposed_channel.json |
| channel.cipher (12): empty_plaintext, one_byte, id_and_from_swapped, valid_private_app_data, exactly_one_block_16, seventeen_bytes_counter_increments, max_239_bytes_15_blocks, packet_id_high_bit_no_sign_extension, packet_id_and_from_2_31, from_node_max, zero_id_zero_from, firmware_capture_cross_check | no | proposed_channel.json |
| channel.data, portnum rule (15): portnum_1_minimal, private_app_with_payload, empty, portnum_absent, portnum_zero_explicit, portnum_last_occurrence_zero, portnum_last_occurrence_nonzero, portnum_after_payload, portnum_nonminimal_varint, nonminimal_tag, portnum_2_32_low_bits_zero, portnum_2_32_plus_256 (A17), portnum_max_u64, portnum_varint_10th_byte_02, portnum_varint_11_bytes | no | proposed_channel.json |
| channel.data, known-field wire types (13): portnum_wire_type_fixed32, payload_wire_type_varint, want_response_varint_ok, want_response_wire_type_2, dest_fixed32_ok, dest_wire_type_varint, source_and_request_id_fixed32_ok, reply_id_and_emoji_fixed32_ok, emoji_wire_type_varint, request_id_wire_type_2, bitfield_varint_ok, bitfield_above_32_bits_not_checked, bitfield_wire_type_fixed32 | no | proposed_channel.json |
| channel.data, parse rules (20): unknown_field_length_delimited_garbage, unknown_field_fixed64, unknown_field_group_start, unknown_field_group_end, wire_type_6, wire_type_7, field_number_zero, max_field_number_ok, field_number_2_29, only_unknown_field, truncated_tag, truncated_varint_value, truncated_length_delimited, truncated_fixed32, truncated_fixed64_unknown, length_u64_max, length_2_63_signed_trap, length_nonminimal, empty_payload, payload_repeated_last_wins (A22) | no | proposed_channel.json |
| channel.select (16): ok_single_key, ok_among_three_keys_order_independent, no_candidate_hash, channel_above_255_matches_nothing, candidate_decrypts_invalid, valid_but_from_unregistered, valid_but_from_registered_to_other_person, node_listed_under_two_owners, node_listed_twice_same_owner, person_with_two_nodes, owner_compared_as_bytes (A13), hash_collision_bound_key_wins, hash_collision_wrong_key_valid_unbound, hash_collision_owner_key_invalid_other_valid, own_key_in_keyring_ok, from_zero_unbound | no | proposed_channel.json |
| audience_gate (8, new format, A18/A22): personal_text, personal_receipts, personal_roster, personal_event, crew_text, crew_receipts, crew_roster, crew_event | no | proposed_audience.json |
| open_as (17, new format, A22): crew_text_ok, crew_event_ok, crew_receipts_ok, friends_event_ok, friends_roster_ok, text_under_personal_key, receipts_under_personal_key, roster_under_crew_key, unknown_crew_key_id, other_friends_key_never_tried, own_personal_key_not_tried_on_friend_channel (A16), crew_key_id_zero_absent_field, wrong_from_node_auth_failed, malformed_header_before_key_selection (A14), type_5_before_key_selection (A14), invalid_body_beats_wrong_audience (A14), same_bytes_personal_and_crew_role (A1) | no | proposed_audience.json |
| attribute (9, new format, A9/A10/A11/A22): decoded_ch0_own_node, decoded_ch0_own_second_node, decoded_ch0_friend_node_unbound, decoded_ch0_unregistered_node, decoded_ch1_sos_not_attributed, own_node_missing_from_registry (A9), own_node_registered_to_other_person (A9), decoded_ch0_without_personal_match (A9), decoded_pki_direct_from_friend (A10) | no | proposed_audience.json |

## Behaviour and timing cases (34 not covered; checklist, not vectors)

| Case | Covered | Where |
| --- | --- | --- |
| Friends event written exactly twice, identical bytes, 2nd at 30 s x J after the 1st | no | checklist P25 |
| Friends event becomes `sent` only after the 2nd attempt's QueueStatus res 0 | no | checklist P25 |
| 2nd attempt's QueueStatus never arrives / link lost after writing it (A6) | no | checklist P25 |
| Late refusal of the 1st attempt after the 2nd was written (A6) | no | checklist P25 |
| `sent` events vs expiry, queue limit and superseding (A5) | no | checklist P26 |
| Superseding per key (crew key vs personal key; old vs new personal key, A24) | no | checklist P31 |
| 50-event limit counts crew and friends events together | no | checklist P46 |
| No receipt or read for any personal-key envelope, duplicates included | no | checklist P24 |
| Receipts sealed with the crew key of the acknowledged envelopes; batches, hold-off, re-receipt limit per crew | no | checklist P27 |
| A receipt under crew key A never counts for an envelope sealed with key B | no | checklist P28 |
| Suppression drops only the first, unsealed receipt on an accepted third-party Receipts under the same crew key | no | checklist P29 |
| Suppression never touches a re-receipt or a read entry | no | checklist P29 |
| Pending first receipt already matched by a duplicate (A8) | no | checklist P29 |
| Pending pair with a read joined (Upgrade) meets suppression (A20) | no | checklist P29 |
| Suppressing node's receipts unreadable by the sender (A7) | no | checklist P29 |
| Quiet delay drawn once per batch, uniform 3 to 8 s; 10 s cap unchanged | no | checklist P30 |
| No stranger-rule announces; announces on handshake and every 24 to 36 min | no | checklist P32 |
| Announce whose uid differs from the registry's uid for its node (A12) | no | checklist P33 |
| An announce never changes the registry | no | checklist P33 |
| Replay window load with 50 / 100 friends' announces (A4) | no | checklist P43 |
| unboundNode: no open, no window, no receipt, no position | no | checklist P16 |
| wrongAudience: no show, no receipt, window untouched | no | checklist P19 |
| Echo rule before the window (A15) | no | checklist P43 |
| Friend invite whose uid or key is the client's own (A2) | no | checklist P39 |
| Scanned invite for an already-held uid with another key; rollback to an older key (A3) | no | checklist P39 |
| Same 32 key bytes in personal and crew role (A1) | no | checklist P38 |
| Role stored with the key; crew key never on a node or used for channel decryption | no | checklist P38, P41 |
| Own-key rotation with unfinished personal-key events (A24) | no | checklist P31 |
| Decoded PRIVATE_APP on channel index other than 0 not processed (A11) | no | checklist P45 |
| PKI-decoded packets never channel-decrypted, attribution (A10) | no | checklist P14 |
| unboundNode warning false alarms from hash collisions (A23) | no | checklist P16 |
| Decoded packets never run through key selection | no | checklist P14 |
| Sender refuses to seal a text/receipts with a personal key or a roster with a crew key (A18) | no | checklist P23 |
| Receipts sent to a sender that lacks the receiver's personal key (A7) | no | checklist P29 |
