// This is a generated file - do not edit.
//
// Generated from bilibili/app/playerunite/v1.proto.

// @dart = 3.3

// ignore_for_file: annotate_overrides, camel_case_types, comment_references
// ignore_for_file: constant_identifier_names
// ignore_for_file: curly_braces_in_flow_control_structures
// ignore_for_file: deprecated_member_use_from_same_package, library_prefixes
// ignore_for_file: non_constant_identifier_names, prefer_relative_imports
// ignore_for_file: unused_import

import 'dart:convert' as $convert;
import 'dart:core' as $core;
import 'dart:typed_data' as $typed_data;

@$core.Deprecated('Use playViewUniteReqDescriptor instead')
const PlayViewUniteReq$json = {
  '1': 'PlayViewUniteReq',
  '2': [
    {
      '1': 'vod',
      '3': 1,
      '4': 1,
      '5': 11,
      '6': '.bilibili.playershared.VideoVod',
      '10': 'vod'
    },
    {
      '1': 'extra_content',
      '3': 4,
      '4': 3,
      '5': 11,
      '6': '.bilibili.app.playerunite.v1.PlayViewUniteReq.ExtraContentEntry',
      '10': 'extraContent'
    },
  ],
  '3': [PlayViewUniteReq_ExtraContentEntry$json],
};

@$core.Deprecated('Use playViewUniteReqDescriptor instead')
const PlayViewUniteReq_ExtraContentEntry$json = {
  '1': 'ExtraContentEntry',
  '2': [
    {'1': 'key', '3': 1, '4': 1, '5': 9, '10': 'key'},
    {'1': 'value', '3': 2, '4': 1, '5': 9, '10': 'value'},
  ],
  '7': {'7': true},
};

/// Descriptor for `PlayViewUniteReq`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List playViewUniteReqDescriptor = $convert.base64Decode(
    'ChBQbGF5Vmlld1VuaXRlUmVxEjEKA3ZvZBgBIAEoCzIfLmJpbGliaWxpLnBsYXllcnNoYXJlZC'
    '5WaWRlb1ZvZFIDdm9kEmQKDWV4dHJhX2NvbnRlbnQYBCADKAsyPy5iaWxpYmlsaS5hcHAucGxh'
    'eWVydW5pdGUudjEuUGxheVZpZXdVbml0ZVJlcS5FeHRyYUNvbnRlbnRFbnRyeVIMZXh0cmFDb2'
    '50ZW50Gj8KEUV4dHJhQ29udGVudEVudHJ5EhAKA2tleRgBIAEoCVIDa2V5EhQKBXZhbHVlGAIg'
    'ASgJUgV2YWx1ZToCOAE=');

@$core.Deprecated('Use playViewUniteReplyDescriptor instead')
const PlayViewUniteReply$json = {
  '1': 'PlayViewUniteReply',
  '2': [
    {
      '1': 'vod_info',
      '3': 1,
      '4': 1,
      '5': 11,
      '6': '.bilibili.playershared.VodInfo',
      '10': 'vodInfo'
    },
  ],
};

/// Descriptor for `PlayViewUniteReply`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List playViewUniteReplyDescriptor = $convert.base64Decode(
    'ChJQbGF5Vmlld1VuaXRlUmVwbHkSOQoIdm9kX2luZm8YASABKAsyHi5iaWxpYmlsaS5wbGF5ZX'
    'JzaGFyZWQuVm9kSW5mb1IHdm9kSW5mbw==');
