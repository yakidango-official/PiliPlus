// This is a generated file - do not edit.
//
// Generated from bilibili/app/playerunite/v1.proto.

// @dart = 3.3

// ignore_for_file: annotate_overrides, camel_case_types, comment_references
// ignore_for_file: constant_identifier_names
// ignore_for_file: curly_braces_in_flow_control_structures
// ignore_for_file: deprecated_member_use_from_same_package, library_prefixes
// ignore_for_file: non_constant_identifier_names, prefer_relative_imports

import 'dart:core' as $core;

import 'package:protobuf/protobuf.dart' as $pb;

import '../../playershared.pb.dart' as $0;

export 'package:protobuf/protobuf.dart' show GeneratedMessageGenericExtensions;

class PlayViewUniteReq extends $pb.GeneratedMessage {
  factory PlayViewUniteReq({
    $0.VideoVod? vod,
    $core.Iterable<$core.MapEntry<$core.String, $core.String>>? extraContent,
  }) {
    final result = PlayViewUniteReq._();
    if (vod != null) result.vod = vod;
    if (extraContent != null) result.extraContent.addEntries(extraContent);
    return result;
  }

  PlayViewUniteReq._();

  factory PlayViewUniteReq.fromBuffer($core.List<$core.int> data,
          [$pb.ExtensionRegistry registry = $pb.ExtensionRegistry.EMPTY]) =>
      PlayViewUniteReq()..mergeFromBuffer(data, registry);
  factory PlayViewUniteReq.fromJson($core.String json,
          [$pb.ExtensionRegistry registry = $pb.ExtensionRegistry.EMPTY]) =>
      PlayViewUniteReq()..mergeFromJson(json, registry);

  static final $pb.BuilderInfo _i = $pb.BuilderInfo(
      _omitMessageNames ? '' : 'PlayViewUniteReq',
      package: const $pb.PackageName(
          _omitMessageNames ? '' : 'bilibili.app.playerunite.v1'),
      createEmptyInstance: PlayViewUniteReq.$_createMessage)
    ..aOM<$0.VideoVod>(1, _omitFieldNames ? '' : 'vod',
        subBuilder: $0.VideoVod.$_createMessage)
    ..m<$core.String, $core.String>(4, _omitFieldNames ? '' : 'extraContent',
        entryClassName: 'PlayViewUniteReq.ExtraContentEntry',
        keyFieldType: $pb.PbFieldType.OS,
        valueFieldType: $pb.PbFieldType.OS,
        packageName: const $pb.PackageName('bilibili.app.playerunite.v1'))
    ..hasRequiredFields = false;

  @$core.Deprecated('See https://github.com/google/protobuf.dart/issues/998.')
  PlayViewUniteReq clone() => deepCopy();
  @$core.Deprecated('See https://github.com/google/protobuf.dart/issues/998.')
  PlayViewUniteReq copyWith(void Function(PlayViewUniteReq) updates) =>
      super.copyWith((message) => updates(message as PlayViewUniteReq))
          as PlayViewUniteReq;

  @$core.override
  $pb.BuilderInfo get info_ => _i;

  @$core.pragma('dart2js:noInline')
  @$core.Deprecated('Use PlayViewUniteReq() / PlayViewUniteReq.new instead')
  static PlayViewUniteReq create() => PlayViewUniteReq._();
  static $pb.GeneratedMessage $_createMessage() => PlayViewUniteReq._();
  @$core.override
  PlayViewUniteReq createEmptyInstance() => PlayViewUniteReq._();
  @$core.pragma('dart2js:noInline')
  static PlayViewUniteReq getDefault() =>
      _defaultInstance ??= $pb.GeneratedMessage.$_defaultFor<PlayViewUniteReq>(
          PlayViewUniteReq.$_createMessage);
  static PlayViewUniteReq? _defaultInstance;

  @$pb.TagNumber(1)
  $0.VideoVod get vod => $_getN(0);
  @$pb.TagNumber(1)
  set vod($0.VideoVod value) => $_setField(1, value);
  @$pb.TagNumber(1)
  $core.bool hasVod() => $_has(0);
  @$pb.TagNumber(1)
  void clearVod() => $_clearField(1);
  @$pb.TagNumber(1)
  $0.VideoVod ensureVod() => $_ensure(0);

  @$pb.TagNumber(4)
  $pb.PbMap<$core.String, $core.String> get extraContent => $_getMap(1);
}

class PlayViewUniteReply extends $pb.GeneratedMessage {
  factory PlayViewUniteReply({
    $0.VodInfo? vodInfo,
  }) {
    final result = PlayViewUniteReply._();
    if (vodInfo != null) result.vodInfo = vodInfo;
    return result;
  }

  PlayViewUniteReply._();

  factory PlayViewUniteReply.fromBuffer($core.List<$core.int> data,
          [$pb.ExtensionRegistry registry = $pb.ExtensionRegistry.EMPTY]) =>
      PlayViewUniteReply()..mergeFromBuffer(data, registry);
  factory PlayViewUniteReply.fromJson($core.String json,
          [$pb.ExtensionRegistry registry = $pb.ExtensionRegistry.EMPTY]) =>
      PlayViewUniteReply()..mergeFromJson(json, registry);

  static final $pb.BuilderInfo _i = $pb.BuilderInfo(
      _omitMessageNames ? '' : 'PlayViewUniteReply',
      package: const $pb.PackageName(
          _omitMessageNames ? '' : 'bilibili.app.playerunite.v1'),
      createEmptyInstance: PlayViewUniteReply.$_createMessage)
    ..aOM<$0.VodInfo>(1, _omitFieldNames ? '' : 'vodInfo',
        subBuilder: $0.VodInfo.$_createMessage)
    ..hasRequiredFields = false;

  @$core.Deprecated('See https://github.com/google/protobuf.dart/issues/998.')
  PlayViewUniteReply clone() => deepCopy();
  @$core.Deprecated('See https://github.com/google/protobuf.dart/issues/998.')
  PlayViewUniteReply copyWith(void Function(PlayViewUniteReply) updates) =>
      super.copyWith((message) => updates(message as PlayViewUniteReply))
          as PlayViewUniteReply;

  @$core.override
  $pb.BuilderInfo get info_ => _i;

  @$core.pragma('dart2js:noInline')
  @$core.Deprecated('Use PlayViewUniteReply() / PlayViewUniteReply.new instead')
  static PlayViewUniteReply create() => PlayViewUniteReply._();
  static $pb.GeneratedMessage $_createMessage() => PlayViewUniteReply._();
  @$core.override
  PlayViewUniteReply createEmptyInstance() => PlayViewUniteReply._();
  @$core.pragma('dart2js:noInline')
  static PlayViewUniteReply getDefault() => _defaultInstance ??=
      $pb.GeneratedMessage.$_defaultFor<PlayViewUniteReply>(
          PlayViewUniteReply.$_createMessage);
  static PlayViewUniteReply? _defaultInstance;

  @$pb.TagNumber(1)
  $0.VodInfo get vodInfo => $_getN(0);
  @$pb.TagNumber(1)
  set vodInfo($0.VodInfo value) => $_setField(1, value);
  @$pb.TagNumber(1)
  $core.bool hasVodInfo() => $_has(0);
  @$pb.TagNumber(1)
  void clearVodInfo() => $_clearField(1);
  @$pb.TagNumber(1)
  $0.VodInfo ensureVodInfo() => $_ensure(0);
}

const $core.bool _omitFieldNames =
    $core.bool.fromEnvironment('protobuf.omit_field_names');
const $core.bool _omitMessageNames =
    $core.bool.fromEnvironment('protobuf.omit_message_names');
