# Festy Mesh Protocol v1: adversarial cases and vector coverage

Reviewer view, formed from `spec/PROTOCOL.md`, `spec/vectors/*.json` and `proto/festy_mesh.proto` only.

Method: an independent implementation written from the spec (`scripts/mk.py`: HKDF, a strict protobuf reader, seal/open, QR, replay window) passes all 215 existing vectors (`scripts/check.py spec/vectors`). The same oracle generated and re-checked every proposal (`scripts/gen_proposals.py`, then `scripts/check.py vector-proposals`: 181 cases, 0 failures). For each proposed `open_errors` case, every section 7 check was also evaluated on its own. A single-reason case fails exactly one check. An `order_*` case fails two or more checks, and the expected error is the first of them in table order. That diagnosis is printed when `gen_proposals.py` runs.

Status keys:

- **Spec**: `DEF` means the spec gives a definite answer (stated after the colon). `AMBIGUOUS` means two reasonable readings exist; both are given.
- **Vectors**: `COVERED` (vector names given), `PARTIAL` (base case covered, variants missing; proposals named), `PROPOSED` (missing; proposals named), `GAP` (missing and not vectorizable in the current format; reason given), `—` (ambiguous, so no vector proposed).

Proposal names below omit the `proposal-` prefix that every proposed case carries in the files.

**Counts.** 156 wire-level cases (K, E, O, B, S, Z, Q, R) plus 34 delivery-policy tests (D):

- 37 fully covered.
- 55 partly covered, with the missing variants proposed.
- 47 missing and proposed.
- 5 missing and not vectorizable (GAP).
- 12 with no vector because they are ambiguous or unspecified, or are not test cases: 7 AMBIGUOUS (E13, E21, E39, B22, S7, Q6, Q9), 2 unspecified (S6, R18), 3 non-cases (K8, O13, Z1).

181 proposed vector cases: crew_key 2, envelope 116 (seal_open 11, open_ok 22, open_errors 74, seal_errors 9), qr 54 (encode 6, decode_ok 13, decode_errors 35), replay 9 scenarios. The numbered findings are at the end of this file.

---

## K. HKDF, keyId, channel name

| ID | Case | Spec | Vectors |
| --- | --- | --- | --- |
| K1 | HKDF-SHA256, `info` strings, 32-byte envelopeKey | DEF | COVERED key1..key4, random5..random8 |
| K2 | Empty salt is the same as 32 zero bytes | DEF (RFC 5869; HMAC pads both to the same block) | COVERED implicitly; oracle asserts both forms match |
| K3 | keyId is a **BE** uint32 of the 4 HKDF bytes; high bit set | DEF | COVERED key3 (`83453049`), random5 (`85ed887e`) |
| K4 | Channel name and QR `id` zero-pad to 8 hex digits | DEF | PARTIAL: key2 (`010bbc67`) has one leading zero nibble. PROPOSED crew_key `key_id_two_leading_zero_bytes` (`00003fa3`), `key_id_one_leading_zero_byte` (`0040da74`), plus seal_open, encode and decode_ok cases with these keys |
| K5 | Channel name is 10 ASCII characters, at most 11 | DEF | COVERED (all crew_key cases) |
| K6 | keyId == 0: encoder omits `key_id` (19-byte overhead) and decoder treats absent as 0 | DEF | GAP: needs a crew key whose keyId is 0 (a 2^32 preimage search). Only the negative side is covered (`key_id_absent`, `key_id_explicit_zero`). Recommend a one-off C or GPU search to add a seal_open with `key_id` omitted |
| K7 | `key_id` is little-endian on the wire and BE in the AAD | DEF | COVERED by every seal_open `aad`/`envelope`. PROPOSED negative `key_id_written_big_endian` (keyIdMismatch) |
| K8 | Crew key not 32 bytes passed to derive | Not wire (QR enforces 32) | — |

## E. FestyEnvelope protobuf decoding (section 3.2)

| ID | Case | Spec | Vectors |
| --- | --- | --- | --- |
| E1 | Any field order | DEF accept | COVERED fields_reversed, fields_shuffled |
| E2 | Duplicate `version`, first invalid, last 1 | DEF last wins | COVERED duplicate_version_last_wins |
| E3 | Duplicate `version`, last invalid | DEF unsupportedVersion | PROPOSED `version_duplicate_last_invalid` |
| E4 | Duplicate `type`, either order | DEF last wins | PROPOSED `duplicate_type_last_wins_first_invalid`, `type_duplicate_last_invalid` |
| E5 | Duplicate `key_id`, either order | DEF last wins | PROPOSED `duplicate_key_id_last_wins_first_wrong`, `key_id_duplicate_last_wrong` |
| E6 | Duplicate `nonce` (msgId from the last one) | DEF | COVERED duplicate_nonce_last_wins; PROPOSED `nonce_duplicate_last_short` |
| E7 | Duplicate `ciphertext` | DEF last wins | PROPOSED `duplicate_ciphertext_last_wins_first_short`, `ciphertext_duplicate_last_16_bytes` |
| E8 | Unknown varint field | DEF skip | COVERED unknown_varint_field_appended; PROPOSED `unknown_varint_value_2pow64_minus_1` (10-byte value) |
| E9 | Unknown fixed64 | DEF skip | COVERED unknown_fixed64_field_inserted |
| E10 | Unknown length-delimited (including zero-length and non-UTF-8 bytes) | DEF skip | COVERED unknown_length_delimited_field; PROPOSED `unknown_ld_field_with_invalid_utf8_and_zero_length` |
| E11 | Unknown fixed32 | DEF skip | COVERED unknown_fixed32_field |
| E12 | Unknown field number > 15 (multi-byte tag), max valid 2^29-1 | DEF skip | COVERED unknown_field_number_over_15; PROPOSED `unknown_field_number_max_2pow29_minus_1` |
| E13 | Field number >= 2^29 (tag varint needs more than 32 bits) | **AMBIGUOUS**: (a) any tag value up to 64 bits, unknown and skipped; (b) invalid protobuf (field numbers end at 2^29-1), `malformed`. Stock Java reads tags as 32 bits: 2^29 << 3 truncates to tag 0, so field 0, so `malformed` | — |
| E14 | Wire type 3 (start group): lone, and a well-formed group | DEF malformed | COVERED group_wire_type_unknown_field (lone). PROPOSED `wire_type_3_start_group_well_formed_group` (stock runtimes skip a well-formed group) |
| E15 | Wire type 4 (end group) | DEF malformed | PROPOSED `wire_type_4_end_group_unknown_field` |
| E16 | Wire type 6 | DEF malformed | COVERED reserved_wire_type_6 |
| E17 | Wire type 7 | DEF malformed | PROPOSED `wire_type_7_unknown_field` |
| E18 | Field number 0 (varint; length-delimited) | DEF malformed | COVERED field_number_zero; PROPOSED `field_number_zero_length_delimited` |
| E19 | Varint of 11 bytes (known field; unknown field) | DEF malformed | COVERED varint_longer_than_10_bytes; PROPOSED `unknown_varint_11_bytes` |
| E20 | Varint of exactly 10 bytes accepted | DEF accept | PROPOSED `ten_byte_varints_for_version_and_type` |
| E21 | 10-byte varint whose 10th byte carries bits above 2^64 (e.g. 10th byte `0x7e`) | **AMBIGUOUS**: (a) `malformed` (overflow); (b) bits dropped. SwiftProtobuf and protobuf-java drop them, so `81 80..80 7e` reads as version 1 and is accepted | — |
| E22 | Non-minimal varints for values and lengths | DEF accept | COVERED non_minimal_varints_version_type, non_minimal_length_prefix |
| E23 | Non-minimal **tag** varints (`88 00` for field 1) | DEF accept (tags are varints) | PROPOSED `non_minimal_tag_varints` (catches decoders that read a 1-byte tag because all tags are <= 15) |
| E24 | `version` compared as 64 bits | DEF | COVERED version_2_pow32_plus_1_not_truncated; PROPOSED `version_ten_byte_2pow63_plus_1` |
| E25 | `type` compared as 64 bits; -1 encoded as a 10-byte varint | DEF unknownType | COVERED type_pow32_plus_1_not_truncated; PROPOSED `type_minus_one_as_ten_byte_varint` |
| E26 | `version` absent; explicit `08 00` | DEF unsupportedVersion | COVERED version_absent; PROPOSED `version_explicit_zero` |
| E27 | `type` absent; explicit `10 00` | DEF unknownType | COVERED type_absent; PROPOSED `type_explicit_zero` |
| E28 | `key_id` absent with a non-zero crew keyId | DEF keyIdMismatch | COVERED key_id_absent |
| E29 | `key_id` explicitly `1d 00000000` | DEF keyIdMismatch | PROPOSED `key_id_explicit_zero` |
| E30 | `key_id` with the wrong wire type (varint carrying the correct value; fixed64) | DEF malformed | PROPOSED `key_id_as_varint`, `key_id_as_fixed64` (stock protobuf-java would skip it as unknown and report keyIdMismatch) |
| E31 | Other wire-type mismatches | DEF malformed | COVERED wire_type_mismatch_version_as_ld, wire_type_mismatch_ciphertext_as_varint; PROPOSED `type_as_fixed32`, `nonce_as_fixed64` |
| E32 | Nonce absent / `22 00` / 11 / 12 / 13 / 16 bytes | DEF badNonceLength except 12 | COVERED nonce_absent, nonce_11_bytes, nonce_13_bytes; PROPOSED `nonce_present_empty` |
| E33 | Ciphertext absent / `2a 00` / 16 / 17 bytes | DEF ciphertextTooShort for 0-16; 17 reaches auth | COVERED ciphertext_absent, ciphertext_16_bytes, ciphertext_17_bytes_auth_fails; PROPOSED `ciphertext_present_empty` |
| E34 | Truncation at every boundary | DEF malformed | PARTIAL: COVERED truncated_inside_ciphertext, truncated_inside_nonce. PROPOSED `truncated_after_type_tag` (tag, no value), `truncated_tag_varint_at_end` (`80`), `truncated_inside_unknown_varint_value`, `truncated_inside_key_id`, `truncated_after_ciphertext_tag` (LD tag, no length), `truncated_inside_two_byte_length` (`2a ce`), `truncated_unknown_fixed64`, `truncated_unknown_fixed32` |
| E35 | Length runs past the end; length varint 2^64-1 | DEF malformed | COVERED length_exceeds_input; PROPOSED `length_varint_2pow64_minus_1` |
| E36 | Length 2^32 + actual (correct if truncated to 32 bits) | DEF malformed: the length is the varint's value and runs past the end. The spec states 64-bit comparison only for version/type, see finding 6 | PROPOSED `ciphertext_length_2pow32_plus_actual_not_truncated`, `nonce_length_2pow32_plus_12_not_truncated` (stock protobuf-java reads lengths as 32 bits and would open these) |
| E37 | Empty input | DEF unsupportedVersion | COVERED empty_input |
| E38 | Open input of 233 / 234 / 244 bytes | DEF accepted (open does not enforce 233) | PROPOSED `envelope_exactly_233_bytes`, `envelope_exactly_234_bytes`, `envelope_244_bytes_open_does_not_enforce_233` |
| E39 | `version = 2` and the rest unparseable (truncated, group, wire-type mismatch) | **AMBIGUOUS**: section 3.3 says a receiver "stops with unsupportedVersion before touching the other fields"; section 7 runs a full parse first, giving `malformed` | — |

## O. Open check order (section 7) for inputs that fail several checks

| ID | Case | Spec | Vectors |
| --- | --- | --- | --- |
| O1 | Parse failure beats a missing version | DEF malformed | COVERED wire_type_mismatch_version_as_ld (version is then effectively absent) |
| O2 | Version beats type | DEF unsupportedVersion | PROPOSED `order_version_beats_type` |
| O3 | Version beats everything later | DEF | COVERED empty_input; PROPOSED `order_version_beats_all_later_checks` |
| O4 | Type beats nonce | DEF unknownType | PROPOSED `order_type_beats_nonce` |
| O5 | Type beats key_id and ciphertext length | DEF | PROPOSED `order_type_beats_key_id_and_ciphertext` |
| O6 | Nonce beats key_id | DEF badNonceLength | PROPOSED `order_nonce_beats_key_id` |
| O7 | Nonce beats ciphertext | DEF | PROPOSED `order_nonce_beats_ciphertext` |
| O8 | key_id beats ciphertext length | DEF keyIdMismatch | PROPOSED `order_key_id_beats_ciphertext_length`, `order_wrong_key_honest_id_short_ciphertext` |
| O9 | Ciphertext length beats auth | DEF | COVERED ciphertext_16_bytes, body_empty_plaintext_is_ciphertext_too_short |
| O10 | key_id beats auth (wrong key, honest id) | DEF | COVERED wrong_key_honest_key_id |
| O11 | Auth beats body checks | DEF authFailed | PROPOSED `order_authFailed_beats_invalid_body` (wrong fromNode over an empty text) |
| O12 | malformedBody beats invalidBody | DEF | PROPOSED `order_malformedBody_beats_invalidBody_181_bytes_bad_utf8`, `order_malformedBody_beats_ts_out_of_range` |
| O13 | Tampered `version` or `key_id` gives `authFailed` (table row 7) | DEF but **unreachable**: see finding 2 | — |
| O14 | AAD built wrongly by a sender (LE integers; serialized header bytes; fromNode 0) | DEF authFailed | PROPOSED `aad_built_little_endian_by_sender`, `aad_built_from_serialized_header_bytes`, `sender_sealed_with_from_node_zero` |

## B. Bodies and limits (section 5)

| ID | Case | Spec | Vectors |
| --- | --- | --- | --- |
| B1 | Text 0 bytes (absent; `12 00`) | DEF invalidBody | COVERED body_text_empty, body_text_empty_present, seal text_empty |
| B2 | Text 1 byte | DEF ok | COVERED text_one_char |
| B3 | Text 180 bytes (1-, 2-, 3- and 4-byte characters) | DEF ok, 232-byte envelope | COVERED text_max_180_ascii/_two_byte/_three_byte/_four_byte; PROPOSED `text_180_bytes_ending_in_two_byte_char`, `text_ts_2pow42_minus_1_max_text_232` (max timestamp, max fromNode, emoji) |
| B4 | Text 181 bytes, including a multi-byte character straddling byte 180 | DEF invalidBody | COVERED body_text_181_bytes, text_181_bytes, text_91_two_byte_chars_182_bytes, text_46_emoji_184_bytes. PROPOSED `text_181_bytes_two_byte_char_straddles_limit`, `text_181_bytes_four_byte_char_straddles_limit`, `body_text_181_bytes_multibyte_tail` |
| B5 | Invalid UTF-8: `ff fe`, `c3 28` | DEF malformedBody | COVERED body_invalid_utf8_text, body_invalid_utf8_uid |
| B6 | Overlong (`c0 af`, `e0 80 80`), encoded surrogate (`ed a0 80`), CESU-8 emoji, above U+10FFFF, 5-byte sequence, sequence truncated at end of string, lone continuation byte | DEF malformedBody (RFC 3629) | PROPOSED `body_overlong_two_byte_slash`, `body_overlong_three_byte_nul`, `body_utf16_surrogate_encoded`, `body_cesu8_surrogate_pair_emoji`, `body_code_point_above_10ffff`, `body_five_byte_sequence`, `body_truncated_utf8_at_end_of_text`, `body_lone_continuation_byte` |
| B7 | Invalid UTF-8 in `display_name` | DEF malformedBody | PROPOSED `body_invalid_utf8_display_name` |
| B8 | Invalid UTF-8 inside an **unknown** LD field | DEF accepted (not a string field) | PROPOSED `body_unknown_ld_field_with_invalid_utf8` |
| B9 | Valid but unusual text: NUL, BOM, U+FFFF, U+10FFFF, C0 controls, ESC, DEL, NFD | DEF accepted unchanged ("MUST NOT be normalised or trimmed") | PROPOSED `text_nul_bom_noncharacter_kept`, `text_c0_controls_allowed_in_text`, `text_nfd_not_normalised` (Swift checkers must compare `.utf8` bytes, because `String ==` treats NFC and NFD as equal) |
| B10 | `sent_at_ms` omitted; explicit `08 00` | DEF 0 | COVERED text_ts_zero_omitted, body_timestamp_omitted_means_zero; PROPOSED `body_explicit_zero_defaults` |
| B11 | `sent_at_ms` 2^42-1 / 2^42 | DEF ok / invalidBody | COVERED text_ts_max, receipts_max_10, body_ts_2pow42, text_timestamp_2pow42; PROPOSED `receipts_ts_2pow42` (seal) |
| B12 | Negative `sent_at_ms` (-1 as a 10-byte varint; INT64_MIN) | DEF invalidBody | COVERED body_ts_negative, text_negative_timestamp; PROPOSED `body_ts_int64_min`, `roster_ts_negative` |
| B13 | `sent_at_ms` as a 10-byte non-minimal varint; as 11 bytes | DEF ok / malformedBody | COVERED body_non_minimal_timestamp (shorter); PROPOSED `body_ts_ten_byte_non_minimal`, `body_varint_11_bytes` |
| B14 | Duplicate `sent_at_ms`, in both directions | DEF last wins | PROPOSED `body_duplicate_ts_last_wins_first_out_of_range`, `body_duplicate_ts_last_out_of_range` |
| B15 | Receipts 0 / 1 / 10 / 11 | DEF | COVERED body_receipts_zero_entries, receipts_empty_list, receipts_one, receipts_max_10, body_receipts_11_entries, receipts_11_entries |
| B16 | All-zero receipt `12 00`; 10 of them; 11 of them | DEF valid entries that still count | COVERED body_receipts_zero_entry_empty_message, receipts_zero_fields; PROPOSED `receipts_ten_empty_entries`, `receipts_eleven_empty_entries`, `body_receipts_eleven_empty_entries` |
| B17 | Receipt fields explicitly zero | DEF ok | PROPOSED `body_receipt_explicit_zero_fields` |
| B18 | Field order inside a receipt; unknown field inside a receipt | DEF | COVERED body_receipts_non_canonical_entry_order_inside, body_receipts_unknown_field_in_entry |
| B19 | `sent_at_ms` between receipt entries | DEF ok | PROPOSED `body_receipts_sent_at_between_entries` |
| B20 | Receipt fields with the wrong wire type; `receipts` as a varint | DEF malformedBody | PROPOSED `body_receipt_msg_id_as_varint`, `body_receipt_from_node_as_fixed64`, `body_receipts_field_as_varint` |
| B21 | Truncation or a group inside a receipt entry | DEF malformedBody | PROPOSED `body_receipt_entry_truncated_inside`, `body_receipt_entry_with_group` |
| B22 | The same `(from_node, msg_id)` twice in one body: does it count twice against the 10 limit, and does open return a list or a set? | **AMBIGUOUS**: "an unordered set to the receiver" against section 10 "return exactly ... body" | — |
| B23 | Receipt with high-bit msg_id, from_node 0xFFFFFFFF | DEF | COVERED receipts_high_bit_msg_id |
| B24 | uid 0 / 1 / 64 / 65 bytes (ASCII and multi-byte) | DEF | COVERED body_roster_uid_empty, roster_min, roster_max, body_roster_uid_65_bytes, roster_uid_65_bytes; PROPOSED `roster_uid_64_and_name_32_bytes_multibyte`, `roster_uid_65_bytes_multibyte`, `body_uid_65_bytes_multibyte` |
| B25 | display_name 0 / 1 / 32 / 33 bytes (multi-byte) | DEF | COVERED roster_name_empty, roster_min, roster_max, roster_unicode_name_32_bytes, roster_name_33_bytes, body_roster_name_*; PROPOSED `roster_name_33_bytes_multibyte`, `body_name_33_bytes_multibyte` |
| B26 | node_num 0 / absent / 0x80000000 (signed in Kotlin) / varint wire type / duplicate | DEF | COVERED roster_node_num_zero, body_roster_node_num_zero, body_roster_node_num_absent; PROPOSED `roster_uid_64_and_name_32_bytes_multibyte` (node_num 2^31), `body_node_num_as_varint`, `body_duplicate_node_num_last_wins_first_zero` |
| B27 | Roster body with no known fields | DEF invalidBody | PROPOSED `body_roster_all_fields_absent` |
| B28 | Unknown fields in bodies (varint, fixed32, fixed64, LD) | DEF skip | COVERED body_unknown_field (varint, fixed32); PROPOSED `body_unknown_fixed64_field`, `body_unknown_ld_field_with_invalid_utf8` |
| B29 | Start group / end group / field 0 in a body | DEF malformedBody | COVERED body_group_wire_type; PROPOSED `body_end_group_wire_type`, `body_field_number_zero` |
| B30 | A body with another type's schema | DEF: roster bytes under `text` parse as text = uid (fields 3 and 4 skipped); text bytes under `receipts` hit an end-group tag inside the "Receipt" (`malformedBody`); text bytes under `roster` give an empty display_name (`invalidBody`) | PROPOSED `body_roster_bytes_under_text_type`, `body_text_bytes_under_receipts_type`, `body_text_bytes_under_roster_type` |
| B31 | Body truncated / wire-type mismatch | DEF malformedBody | COVERED body_truncated_text, body_text_field_as_varint, body_timestamp_as_ld |
| B32 | Plaintext larger than the text limit via unknown padding | DEF ok (limits are per field) | PROPOSED `body_text_180_bytes_plus_unknown_padding` |
| B33 | Duplicate text, last wins | DEF | COVERED body_duplicate_text_last_wins |

## S. Seal errors and seal check order (section 7)

| ID | Case | Spec | Vectors |
| --- | --- | --- | --- |
| S1 | invalidBody before badNonceLength | DEF | COVERED invalid_body_wins_over_bad_nonce; PROPOSED `invalid_roster_wins_over_empty_nonce` |
| S2 | Nonce 0 / 11 / 13 / 16 bytes | DEF badNonceLength | COVERED nonce_empty, nonce_11_bytes, nonce_13_bytes; PROPOSED `nonce_16_bytes` |
| S3 | fromNode 0 / 0xFFFFFFFF in the AAD | DEF legal | COVERED text_from_node_zero; PROPOSED `text_ts_2pow42_minus_1_max_text_232` |
| S4 | payloadTooLarge | DEF but unreachable with valid bodies | GAP (cannot be triggered through seal) |
| S5 | Seal input with invalid UTF-8 | DEF invalidBody | GAP (cannot be expressed as a JSON/Swift/Kotlin string) |
| S6 | Seal with `type` outside 1..3 | Not specified (no error named) | — (finding 9) |
| S7 | Sender's `fromNode` for the AAD: the `MeshPacket.from` it writes (phone apps normally write 0 and the node fills it in) or its node number | **AMBIGUOUS**, see finding 4. Receiver side PROPOSED `sender_sealed_with_from_node_zero` (authFailed) | — |
| S8 | Ciphertext 127 / 128 bytes (length varint 1 to 2 bytes) | DEF | PARTIAL: 128 COVERED roster_max (154 bytes); 127 missing. PROPOSED `ciphertext_127_bytes_one_byte_length` (152 bytes), `ciphertext_128_bytes_two_byte_length` |

## Z. Size budget (section 6)

| ID | Case | Spec | Vectors |
| --- | --- | --- | --- |
| Z1 | Table arithmetic | Verified correct: text 7+1+2+180 = 190, ct 206, env 24+2+206 = 232; receipts 7+160 = 167, 183, 209; roster 7+66+34+5 = 112, 128, 154; overhead 24 (19 without key_id); receipt 14+2 = 16 | — |
| Z2 | Exactly 232 bytes | DEF | COVERED text_max_180_*; PROPOSED `text_180_bytes_ending_in_two_byte_char`, `text_ts_2pow42_minus_1_max_text_232` |
| Z3 | Seal of 233 / 234 bytes | Unreachable | GAP |
| Z4 | Open of 233 / 234 / 244 bytes | DEF accept | PROPOSED (see E38) |

## Q. Crew QR (section 8); decoder steps run in table order

| ID | Case | Spec | Vectors |
| --- | --- | --- | --- |
| Q1 | Prefix: wrong scheme, upper-case scheme, other host, leading space, no `?`, empty, `join/` | DEF badScheme | COVERED scheme_http, scheme_uppercase, host_other, leading_space, no_question_mark, empty_string, path_after_join |
| Q2 | Upper-case host `JOIN`; mixed-case scheme; `#` before `?` | DEF badScheme (prefix check first) | PROPOSED `host_uppercase`, `scheme_mixed_case`, `hash_before_question_mark` |
| Q3 | `#` anywhere after the prefix | DEF malformed | COVERED fragment, fragment_beats_missing_field; PROPOSED `hash_beats_empty_items` |
| Q4 | Empty query, trailing/leading `&`, item without `=`, empty name, duplicate known/unknown name | DEF malformed | COVERED empty_query, trailing_ampersand, leading_ampersand, item_without_equals, empty_param_name, duplicate_known_param, duplicate_unknown_param |
| Q5 | Duplicate beats missing field | DEF malformed | PROPOSED `duplicate_unknown_beats_missing_field` |
| Q6 | `=` inside a value (`n=a=b`, `x=1=2`) | **AMBIGUOUS**: (a) split on the first `=` (key_padded implies this for `k`); (b) more than one `=` makes the item not `name=value`, so `malformed` | — |
| Q7 | `??` (first item named `?v`) | DEF missingField | PROPOSED `double_question_mark` |
| Q8 | Parameter-name case (`V=1`) | DEF (exact names) missingField | PROPOSED `param_name_uppercase_V` |
| Q9 | Percent-encoded parameter name (`%76=1`) | **AMBIGUOUS**: "Only `n` is percent-decoded" may mean only n's value (names never decoded) or that names are decoded too | — |
| Q10 | Each required parameter missing; missing beats a bad k; missing beats a bad v | DEF missingField | COVERED missing_v/_id/_k/_n, missing_n_beats_bad_k; PROPOSED `missing_field_beats_bad_version` |
| Q11 | Unknown parameters ignored (first, last, empty value) | DEF | COVERED unknown_extra_param_ignored, unknown_extra_param_first; PROPOSED `unknown_param_empty_value` |
| Q12 | `v`: 2, `01`, empty, `%31`, `1.0`, `+1`, `1 ` | DEF unsupportedVersion | COVERED version_2, version_leading_zero, version_empty, version_percent_encoded_not_decoded; PROPOSED `version_1_0`, `version_plus_1`, `version_trailing_space` |
| Q13 | Version beats a bad key | DEF | COVERED version_beats_bad_key |
| Q14 | `k`: padded, `+`, `/`, 42, 44, 45 chars, empty, invalid char, 31/33 bytes, `%`-escaped, trailing space | DEF badKey | COVERED key_padded, key_standard_alphabet_plus/_slash, key_42_chars, key_44_chars, key_empty, key_invalid_char, key_31_bytes, key_33_bytes; PROPOSED `key_45_chars`, `key_percent_escaped_char`, `key_trailing_space` |
| Q15 | `k` with non-zero trailing bits accepted | DEF | COVERED k_nonzero_trailing_bits_accepted |
| Q16 | Bad key beats a malformed id; bad key beats an id mismatch | DEF badKey | COVERED bad_key_beats_bad_id; PROPOSED `bad_key_beats_key_id_mismatch` |
| Q17 | `id`: upper / mixed case, zero-padded | DEF ok | COVERED uppercase_key_id; PROPOSED `id_mixed_case`, `id_zero_padded` |
| Q18 | `id`: 7 / 9 digits, non-hex, empty, `+febea63`, `0x...`, full-width digit, Arabic-Indic digit | DEF malformed | COVERED id_7_digits, id_9_digits, id_not_hex, id_empty; PROPOSED `id_plus_sign` (Swift `UInt32(_:radix:)` and Kotlin `toLong(16)` accept a leading `+`), `id_0x_prefix`, `id_fullwidth_digit`, `id_arabic_indic_digit` (Java's `Character.digit` accepts these) |
| Q19 | `id` beats name (mismatch; malformed id) | DEF | COVERED id_beats_bad_name; PROPOSED `id_malformed_beats_bad_name` |
| Q20 | `%` escapes: lower case, mixed case, invalid, truncated, lone `%`, `%+1`, `% 1`, full-width hex digit | DEF badName for bad escapes | COVERED lowercase_percent_escapes, name_bad_escape_zz, name_truncated_escape, name_lone_percent_end; PROPOSED `name_mixed_case_escape_digits`, `name_escape_with_plus_sign`, `name_escape_with_space` (Python `int(h, 16)` accepts both), `name_escape_non_ascii_hex_digit` |
| Q21 | Escaped unreserved characters; `%25` is not decoded twice | DEF | PROPOSED `name_escaped_unreserved`, `name_percent_25_not_double_decoded` |
| Q22 | `+` is a literal plus | DEF | COVERED plus_is_literal_plus |
| Q23 | Raw space; single space; trailing raw space not trimmed | DEF accept | COVERED raw_space_in_name; PROPOSED `name_single_space`, `name_trailing_raw_space_not_trimmed` |
| Q24 | Raw non-ASCII; 16 raw `é` = 32 bytes ok; 17 = 34 bytes | DEF | COVERED raw_non_ascii_in_name; PROPOSED `name_16_raw_two_byte_chars_32_bytes`, `name_17_raw_two_byte_chars_34_bytes` |
| Q25 | Raw `/`, raw `?` | DEF accept | COVERED raw_slash_in_name; PROPOSED `name_raw_question_mark` |
| Q26 | Controls: `%00`, `%1F`, `%7F`, `%0A`, `%0D`; raw TAB, NUL, DEL; trailing raw `\n` / `\r\n` (QR scanners often append these) | DEF badName | COVERED name_nul, name_unit_separator, name_delete, name_newline; PROPOSED `name_escaped_cr`, `name_raw_tab`, `name_raw_nul`, `name_raw_delete`, `name_trailing_newline_from_scanner`, `name_trailing_crlf` |
| Q27 | C1 controls allowed (escaped; raw) | DEF | COVERED c1_control_allowed; PROPOSED `name_raw_c1_control_allowed` |
| Q28 | Name 0 / 32 / 33 bytes (ASCII and multi-byte) | DEF | COVERED name_empty, exactly_32_bytes(_multibyte), name_33_bytes, name_17_two_byte_chars_34_bytes; PROPOSED `name_33_bytes_multibyte_tail` |
| Q29 | Name with invalid UTF-8 (FF, truncated, overlong 2- and 3-byte, surrogate, CESU-8, above U+10FFFF) | DEF badName | COVERED name_invalid_utf8_ff, name_invalid_utf8_truncated_sequence, name_overlong_encoding; PROPOSED `name_overlong_three_byte`, `name_surrogate_escape`, `name_cesu8_surrogate_pair`, `name_code_point_above_10ffff` |
| Q30 | NFD name preserved; BOM / non-character allowed | DEF (no normalisation step exists) | PROPOSED `name_nfd_preserved`, `name_noncharacter_and_bom_allowed` |
| Q31 | Encoder output: unreserved kept, everything else `%XX` upper-case, including the sub-delimiters `!*'()` (left raw by `encodeURIComponent` and `URLEncoder`) | DEF | COVERED simple, reserved_chars, tilde_dot_dash_underscore, unicode, emoji; PROPOSED `encode_sub_delims_always_escaped`, `encode_space_only_name`, `encode_nfd_name_not_normalised`, `encode_c1_control_escaped`, `encode_eight_emoji_32_bytes`, `encode_key_id_zero_padded` |
| Q32 | Encoder given an invalid name (empty, 33 bytes, control character) | Not specified (no error name, no `encode_errors` group) | GAP (finding 9) |

## R. Replay window (section 9)

| ID | Case | Spec | Vectors |
| --- | --- | --- | --- |
| R1 | Exactly MAX_AGE old accepted; one ms older is stale | DEF | COVERED freshness_boundaries |
| R2 | Exactly MAX_FUTURE ahead accepted; +1 is future | DEF | COVERED freshness_boundaries |
| R3 | Expiry runs on stale and on future calls | DEF | COVERED step1_runs_even_when_call_is_stale, step1_runs_even_when_call_is_future |
| R4 | A stored entry exactly MAX_AGE old is kept | DEF (strict `<`) | COVERED entries_expire_after_max_age (step 3) |
| R5 | The **same** envelope replayed after its entry expired | DEF stale (the original sentAt is now too old) | PROPOSED `replay_after_expiry_is_stale_not_accept` |
| R6 | The same pair with a new sentAt after expiry | DEF accept | COVERED entries_expire_after_max_age (step 4) |
| R7 | Capacity evicts the smallest sentAt; a new oldest entry is inserted then evicted but still `accept` | DEF | COVERED capacity_evicts_smallest_sent_at, capacity_one |
| R8 | Equal sentAt: the oldest insertion is evicted | DEF | COVERED capacity_ties_evict_oldest_insertion |
| R9 | A new entry that **ties** the oldest sentAt evicts the older insertion, not itself | DEF | PROPOSED `new_entry_tying_oldest_sent_at_evicts_older_insertion` |
| R10 | A duplicate refreshes neither the stored sentAt nor the insertion sequence | DEF (step 4 returns before any change) | PROPOSED `duplicate_does_not_refresh_sent_at`, `duplicate_does_not_refresh_insertion_sequence` (capacity_ties does not tell these apart) |
| R11 | Same msgId from different nodes | DEF independent | COVERED basic_accept_then_duplicate; PROPOSED `same_msg_id_three_nodes_capacity_two` |
| R12 | Extreme ids | DEF | COVERED extreme_ids |
| R13 | Stale beats duplicate | DEF | PROPOSED `stale_beats_duplicate` |
| R14 | Clock goes backwards: a stored message re-heard reports `future`, not `duplicate`; nothing is expired | DEF | PROPOSED `clock_backwards_future_beats_duplicate` |
| R15 | Clock jumps forward (purging the window) and is then corrected: an old message is accepted again | DEF (security note, finding 11) | PROPOSED `clock_forward_jump_purges_then_replay_accepted` |
| R16 | `nowMs < MAX_AGE_MS` (negative floor; unsigned arithmetic would underflow) | DEF | PROPOSED `now_near_epoch_no_unsigned_underflow` |
| R17 | A rejected message is not remembered | DEF | COVERED rejected_messages_are_not_remembered |
| R18 | One window per crew or one for all crews; do receipts and roster envelopes go through it? | Not specified (section 7 implies every successful open) | — (minor) |

---

## D. Delivery policy (section 11): precise test cases

No vectors exist. Times are relative to `t = 0` at the first event. `J` is the jitter factor in [0.75, 1.25]; tests should inject it. Cases marked (AMB) depend on an ambiguous reading (see the final summary).

**Envelope and packet**

- D1. A text send produces one `MeshPacket` with `portnum = 256`, `to = 0xFFFFFFFF`, `hop_limit = 3`, `want_ack = true`, channel = the crew channel index, and `payload` = the sealed envelope (<= 233 bytes).
- D2. A Receipts send uses `want_ack = false`, with the same port, `to` and hop limit.
- D3. Retries re-send identical bytes: capture the payload of attempts 1..5; all five are byte-identical (same nonce, same msgId).
- D4. Node number changes (A to B) after a text was sealed for A and before a retry: no envelope is ever written with that nonce under fromNode B, and the text ends `failed`. (AMB: the reason code, and whether an unsealed queued text is simply sealed for B.)

**Retry schedule** (`delay(n) = min(300 s, 20 s × 2^(n-1)) × J`, where n = attempts so far)

- D5. Attempt 1 at t = 0 with no ack and no receipt: attempt 2 is due at 20 s × J, in [15, 25] s, measured from the attempt-1 send.
- D6. Attempt 3 is due 40 s × J (in [30, 50]) after attempt 2; attempt 4 is 80 s × J ([60, 100]) after attempt 3; attempt 5 is 160 s × J ([120, 200]) after attempt 4.
- D7. After attempt 5 there is no sixth attempt. The text becomes `failed(noReceipt)` 300 s × J after attempt 5: [225, 375] s if the cap applies before jitter, or [225, 300] s if after (AMB). With J = 1 this is t = 600 s.
- D8. Jitter = 1 exactly: transitions happen at t = 20, 60, 140, 300 s, and `failed` at 600 s.
- D9. The cap only matters at n >= 5 (delay(5) = min(300, 320)); with injected J = 1.25, check whichever reading is chosen.
- D10. Refusal (`QueueStatus.res != 0`) on attempt 2: the attempt counter stays at 1 and a retry is due 10 s × J ([7.5, 12.5] s) later. That retry, if accepted, is attempt 2 and the 40 s schedule follows from it.
- D11. Ten refusals in a row: after the 10th, no 11th refusal-retry at 10 s. (AMB: what follows, whether `failed` (which reason) or the normal schedule, and whether the limit of 10 is per text, per attempt or consecutive.)
- D12. Link down at t = 10 s (after attempt 1 at 0) and up at t = 500 s: no packet written while it is down, and the attempt counter is still 1 at 500 s. (AMB: whether attempt 2 fires at 500 s or at 500 s + the remaining delay.)
- D13. A receipt for `(our node, msgId)` at t = 30 s (after attempt 2) gives `delivered`, and no attempt 3 is ever sent.
- D14. A routing ack for the packet id gives `heardOnMesh`; retries continue (the ack only shows that a neighbour relayed it), and a later receipt gives `delivered`.
- D15. States never go back: `heardOnMesh` after `delivered` is ignored; a late node ack after `failed` is ignored.
- D16. A receipt after `failed(noReceipt)` (t = 700 s) gives `delivered`.
- D17. Expiry: a text stays `queued` (link down) from t = 0. At t = 12 h − 1 ms it is still `queued`; at 12 h it is `failed(expired)` and is never sent. A text already `handedToNode` at 11 h is not expired at 12 h by this rule (it fails through the retry rules instead).
- D18. Queue cap: with 200 unfinished texts, a 201st enqueue is rejected. (AMB: rejected, or the oldest dropped; and whether `failed` texts count as unfinished.)
- D19. Persistence: kill the process after enqueue and before the first send. After restart the text is present (and, if already sealed, has the same envelope bytes). Kill after attempt 2; after restart the counter is 2 and the next delay is delay(2).

**Receipts (receiver side)**

- D20. One text accepted at t = 0: one Receipts envelope with 1 entry `(from_node = MeshPacket.from of the text, msg_id = BE nonce[0..8])` at t = 3 s.
- D21. Texts at t = 0 and 2 s: one envelope with 2 entries at t = 5 s.
- D22. Texts at t = 0, 2, 4, 6, 8, 10 s: flush at t = 10 s (10 s after the first pending entry, not 3 s after the last). The text at 10 s goes either into that flush or into a new batch flushing at 13 s; define which.
- D23. 11 texts at t = 0: at t = 3 s, two envelopes with 10 and 1 entries.
- D24. 25 texts: three envelopes of 10, 10 and 5 entries, each <= 209 bytes.
- D25. A duplicate of an accepted text (window verdict `duplicate`) at t = 60 s: the UI is not updated again, and a new receipt is flushed at t = 63 s.
- D26. A duplicate of the same text arriving within the 3 s window: (AMB) one entry or two. One is recommended.
- D27. No receipt for: `stale`, `future`, `authFailed`, `keyIdMismatch`, any other open error (AMB for `malformedBody` / `invalidBody`, which are authentic but invalid), and for Receipts or roster envelopes.
- D28. Pending receipts older than 30 min are dropped. Link down from t = 0 with a pending receipt at t = 1 s: link up at 30 min + 2 s, and that receipt is not sent. A receipt pending since 29 min is sent.
- D29. A Receipts envelope is never retried, even with no ack or a refusal. (AMB: whether a refusal re-queues it.)

**Receipts (sender side)**

- D30. A receipt entry whose `from_node` != our node number and whose msg_id matches is ignored; with `from_node == ours` it gives `delivered`.
- D31. A Receipts envelope whose own fromNode equals our node (an echo of our own receipt) does not mark anything `delivered`. (AMB, implied by "any other member".)
- D32. The Receipts envelope must itself open (all of section 7) and pass the replay window. A replayed receipts envelope is a `duplicate` and is harmless either way.

**Node flow control**

- D33. With `QueueStatus.free = 2`, at most 2 packets are written before the next `QueueStatus`.
- D34. A node that never sends `QueueStatus`: sending resumes after a bounded wait. The spec says "a few seconds"; pick a number (for example 5 s) and pin it.

---

## Findings

1. **[contract-breaking] Section 3.2 says "Standard protobuf parsing", but its pinned edge cases contradict stock runtimes.** Generated protobuf-java/javalite parsers (what a Kotlin implementer reaches for), C++ and upb all:
   - store a known field with the wrong wire type as an unknown field;
   - skip well-formed groups;
   - read `uint32`/enum fields and lengths as 32 bits, truncating.

   SwiftProtobuf also truncates `uint32`. With a stock Kotlin decoder, `version_2_pow32_plus_1_not_truncated` and `type_pow32_plus_1_not_truncated` would **open successfully**: the value truncates to 1 and the AAD matches. Other vectors would fail with the wrong error: `wire_type_mismatch_version_as_ld` gives unsupportedVersion, `wire_type_mismatch_ciphertext_as_varint` gives ciphertextTooShort, `body_text_field_as_varint` gives invalidBody, and `body_timestamp_as_ld` opens with `sent_at_ms = 0`.

   **Fix:** say a hand-written (or pre-validating) decoder is REQUIRED, and that every varint (tag, length, value) is decoded as an unsigned 64-bit value. **Pinned by:** the existing vectors, plus proposals `key_id_as_varint`, `wire_type_3_start_group_well_formed_group`, `ciphertext_length_2pow32_plus_actual_not_truncated`, `nonce_length_2pow32_plus_12_not_truncated`.

2. **[minor] Section 7, table row 7 lists tampered `version` or `key_id` as `authFailed`; that is unreachable.** Any changed version value stops at check 2, and any changed key_id value at check 5. Re-encodings of the same value authenticate, because the AAD is built from values. Only a type change between 1, 2 and 3 reaches check 7 (`type_header_changed_text_to_receipts`). **Fix:** reword row 7 to "nonce, ciphertext, type (within 1..3), wrong key, wrong fromNode".

3. **[contract-breaking, forward compatibility] Section 3.3 contradicts the section 7 order.** Section 3.3 says a receiver "stops with unsupportedVersion before touching the other fields"; section 7 parses everything first (`malformed`). Section 3.2 says version bumps are how incompatible changes are made, so a v2 envelope that does not parse as v1 is exactly the case that decides whether the user sees "update the app" or "corrupt packet". **Fix:** choose one. Either "full parse first" (edit 3.3), or "if field 1 is a well-formed varint other than 1, report unsupportedVersion even if the rest is malformed". Then add the vector `version_2_then_truncated`.

4. **[contract-breaking] Sections 1 and 4: the AAD `fromNode` is "MeshPacket.from of the packet carrying the envelope".** Meshtastic phone clients normally leave `from = 0` and the node fills in its own number. Reading (a): the sender seals with what it writes (0), and every receiver gets authFailed. Reading (b): the sender seals with its node's number (`MyNodeInfo.my_node_num`). **Fix:** "senders use their node's node number; receivers use `MeshPacket.from` as received". **Pinned by:** `sender_sealed_with_from_node_zero` (receiver side), and a delivery test that the sealed AAD contains `my_node_num`.

5. **[minor] Section 5 calls receipts "an unordered set", while section 10 requires an exact `body` match.** Reading (a), a list: duplicates count toward the 1..10 limit and are returned in wire order. Reading (b), a set: duplicates are collapsed, so 11 entries with one duplicate are valid. **Fix:** define list semantics. **Pin with:** open_ok `receipts_duplicate_entry_kept` and open_errors `receipts_11_entries_one_duplicate` (invalidBody).

6. **[minor] Section 3.2 states the 64-bit rule only for version and type.** Three edges are open:
   - E21: a 10-byte varint with bits above 2^64. Malformed, or the extra bits dropped (what Swift and Java runtimes do)?
   - E13: field numbers at or above 2^29.
   - E36: lengths. I treated these as definite (the value runs past the end).

   **Fix:** "a varint whose value exceeds 2^64-1 is malformed; field numbers above 2^29-1 are malformed". **Pin with:** a version encoded `81 80 80 80 80 80 80 80 80 7e` and a field-2^29 tag.

7. **[minor] Section 8: an `=` inside a value (Q6).** Split on the first `=` (as `key_padded` implies), or `malformed`? **Pin with:** `n=a=b`.

8. **[minor] Section 8: percent-encoded parameter names (Q9).** "Only `n` is percent-decoded" does not say whether names are decoded. **Pin with:** `%76=1`, which should give missingField if names are never decoded.

9. **[minor] Unspecified errors.**
   - Seal has no error for `type` outside 1..3.
   - The seal steps never list the nonce-length check, although step 1 refers to it.
   - The QR encoder has no error for an invalid name, and there is no `encode_errors` group.

   **Fix:** add the nonce check as seal step 1b; use `unknownType` for an unknown type in seal; add `encode_errors` (`badName`).

10. **[minor] Error-name consistency.** Every `expect_error` string in the vectors matches a string in the spec. Two small issues:
    - Section 5 lists "valid UTF-8" among the limits (which suggests invalidBody), while section 7 row 8 makes it malformedBody on open. This is consistent only because check 8 runs first; say so.
    - `envelope.json` reuses the names `nonce_11_bytes` and `nonce_13_bytes` in both `open_errors` and `seal_errors`. Use unique names.

11. **[security] Section 9: a forward clock jump.** A receiver whose clock jumps more than 24 h ahead, and is then corrected, has purged its window and re-accepts replays of recent envelopes (`clock_forward_jump_purges_then_replay_accepted`). A backward jump makes a duplicate return `future`, so no receipt is sent (R14). **Fix:** track the highest `nowMs` seen and refuse to expire on a rollback, or document the risk.

12. **[security, informational] Sections 4 and 11: the trust model.** Any crew member can seal under any fromNode. Members can therefore forge texts from other members and forge receipts (marking texts `delivered`). Section 4's "re-sent under another node number fails authentication" holds only against outsiders. State the trust model.

13. **[data-loss / minor] Section 11 ambiguities.**
    - Jitter applied before or after the 300 s cap.
    - The scope of the refusal limit, and what happens after 10 refusals.
    - Whether the retry timer pauses or resets while the link is down.
    - [data-loss] The 201st text when 200 are queued: reject it or drop the oldest?
    - The garbled node-number-change sentence, and whether sealing (and so `sent_at_ms`) happens at enqueue or at first send.
    - Receipts for authentic but invalid texts (malformedBody/invalidBody). With no receipt, the sender retries 5 times and marks `failed` although the text was received.
    - Dedupe of pending receipts within one batch.
    - The batching boundary at exactly 10 s.
    - Receipts envelopes from our own node.
    - The undefined "a few seconds".

14. **[minor] The GAP for keyId 0.** No vector exercises the 19-byte overhead path or an envelope with `key_id` omitted that opens. A one-off 2^32 search (C or GPU) for a crew key whose keyId is 0 would close it.
