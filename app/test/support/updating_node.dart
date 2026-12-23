// A radio that takes firmware updates (node protocol 1.21), for tests: the
// same rules as firmware/core/src/firmware_update.cpp, with switches to lose
// frames or refuse the image.
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha512;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:ghostwave_app/src/gen/ghostwave.pb.dart' as pb;

import '../link/fake_node.dart';

class UpdatingNode {
  UpdatingNode({String firmware = 'ghostwave-heltec_v3 0.1.0-dev.22', int slot = 1024 * 1024}) {
    node
      ..protocolMinor = 21
      ..firmware = firmware
      ..updateMaxBytes = slot;
    node.onRequest.listen(_on);
  }

  final FakeNode node = FakeNode();

  /// What UpdateStatus offers.
  int maxData = 144, window = 8;

  /// The image as received so far, and the one that was accepted.
  final BytesBuilder _got = BytesBuilder();
  Uint8List? accepted;
  bool receiving = false;
  int size = 0;
  List<int> want = const [];
  pb.UpdateBegin? begun;

  /// Drop this many UpdateData frames (the next ones), as a lossy link would.
  int dropData = 0;

  /// Answer nothing to this many acknowledged frames.
  int swallowAcks = 0;

  /// Refuse UpdateBegin with this error.
  pb.Error? refuseBegin;

  /// Fail at UpdateEnd with this reason even if the image is whole.
  String? failEnd;

  /// Close the link when this many bytes have arrived.
  int? dropLinkAt;

  int dataFrames = 0, aborts = 0, begins = 0;

  pb.FromRadio _status(int req, pb.UpdateStatus_State state, {String detail = ''}) => pb.FromRadio(
    reqId: req,
    updateStatus: pb.UpdateStatus(
      state: state,
      nextOffset: _got.length,
      size: size,
      maxData: maxData,
      window: window,
      detail: detail,
    ),
  );

  void _on((FakeConnection, pb.ToRadio) e) {
    final (c, r) = e;
    switch (r.whichRequest()) {
      case pb.ToRadio_Request.updateBegin:
        begins++;
        if (refuseBegin != null) {
          c.send(pb.FromRadio(reqId: r.reqId, error: refuseBegin));
          return;
        }
        begun = r.updateBegin;
        _got.clear();
        size = r.updateBegin.size;
        want = r.updateBegin.sha512;
        receiving = true;
        c.send(_status(r.reqId, pb.UpdateStatus_State.RECEIVING));
      case pb.ToRadio_Request.updateData:
        dataFrames++;
        if (!receiving) {
          c.send(_status(r.reqId, pb.UpdateStatus_State.IDLE));
          return;
        }
        if (dropData > 0) {
          dropData--;
          return;
        }
        final ok = r.updateData.offset == _got.length;
        if (ok) _got.add(r.updateData.data);
        final cut = dropLinkAt;
        if (cut != null && _got.length >= cut) {
          dropLinkAt = null;
          c.drop();
          return;
        }
        if (ok && r.reqId == 0) return;
        if (r.reqId != 0 && swallowAcks > 0) {
          swallowAcks--;
          return;
        }
        c.send(_status(r.reqId, pb.UpdateStatus_State.RECEIVING));
      case pb.ToRadio_Request.updateEnd:
        final image = _got.toBytes();
        final whole = image.length == size && listEquals(sha512.convert(image).bytes, want);
        receiving = false;
        if (!whole || failEnd != null) {
          c.send(_status(r.reqId, pb.UpdateStatus_State.FAILED, detail: failEnd ?? 'the firmware arrived damaged'));
          return;
        }
        accepted = image;
        c.send(_status(r.reqId, pb.UpdateStatus_State.DONE));
      case pb.ToRadio_Request.updateAbort:
        aborts++;
        receiving = false;
        _got.clear();
        c.send(_status(r.reqId, pb.UpdateStatus_State.IDLE));
      case pb.ToRadio_Request.listContacts:
        c.send(pb.FromRadio(reqId: r.reqId, contactsEnd: pb.ContactsEnd()));
      case pb.ToRadio_Request.listChannels:
        c.send(pb.FromRadio(reqId: r.reqId, channelsEnd: pb.ChannelsEnd()));
      case pb.ToRadio_Request.getPosition:
        c.send(pb.FromRadio(reqId: r.reqId, position: pb.OwnPosition()));
      case pb.ToRadio_Request.getStatus:
        c.send(pb.FromRadio(reqId: r.reqId, status: pb.Status()));
      default:
        break;
    }
  }
}
