import 'package:PiliPlus/grpc/bilibili/app/playerunite/v1.pb.dart';
import 'package:PiliPlus/grpc/bilibili/playershared.pb.dart';
import 'package:PiliPlus/grpc/grpc_req.dart';
import 'package:PiliPlus/grpc/url.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:fixnum/fixnum.dart';

abstract final class PlayerGrpc {
  /// 每个画质只给一种编码，优先给 [codec]
  static Future<LoadingState<PlayViewUniteReply>> playView({
    required int aid,
    required int cid,
    int? epid,
    String? seasonId,
    required int qn,
    CodeType? codec,
  }) {
    return GrpcReq.request(
      GrpcUrl.playViewUnite,
      PlayViewUniteReq(
        vod: VideoVod(
          aid: Int64(aid),
          cid: Int64(cid),
          qn: Int64(qn),
          fnval: 4048,
          forceHost: 2,
          fourk: true,
          preferCodecType: codec,
        ),
        extraContent: [
          if (epid != null) MapEntry('ep_id', epid.toString()),
          if (seasonId != null) MapEntry('season_id', seasonId),
        ],
      ),
      PlayViewUniteReply.fromBuffer,
    );
  }
}
