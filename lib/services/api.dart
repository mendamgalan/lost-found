import 'package:firebase_core/firebase_core.dart';

import 'backend.dart';

export 'backend.dart' show ApiException;

class Api {
  Api({this.call});
  final Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)?
  call;
  static Api shared = Api();

  /// Runs a backend operation. On the Firebase Spark plan there are no Cloud
  /// Functions, so operations run on the device against Firestore
  /// (see backend.dart) and are protected by firestore.rules.
  Future<Map<String, dynamic>> run(
    String op, [
    Map<String, dynamic> payload = const {},
  ]) async {
    if (call != null) {
      return call!(op, payload);
    }
    final result = await Backend.shared.dispatch(op, payload);
    return Map<String, dynamic>.from(encode(result) as Map);
  }
}

Map<String, dynamic> jsonMap(dynamic v) =>
    Map<String, dynamic>.from(v as Map? ?? {});
List<Map<String, dynamic>> jsonRows(dynamic v) =>
    (v as List? ?? []).map(jsonMap).toList();
String errorText(Object e) => e is ApiException
    ? e.message
    : e is FirebaseException
    ? switch (e.code) {
        'permission-denied' => 'Энэ үйлдлийг хийх эрхгүй байна.',
        'not-found' => 'Мэдээлэл олдсонгүй.',
        'unavailable' => 'Холболтоо шалгаад дахин оролдоно уу.',
        'failed-precondition' => 'Өгөгдлийн сангийн индекс бэлэн биш байна. Түр хүлээгээд дахин оролдоно уу.',
        'aborted' => 'Өөрчлөлт давхцлаа. Дахин оролдоно уу.',
        _ => 'Дахин оролдоно уу.',
      }
    : e is ArgumentError
    ? e.message.toString()
    : 'Холболтоо шалгаад дахин оролдоно уу.';
