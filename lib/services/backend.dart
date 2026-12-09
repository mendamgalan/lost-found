// Firebase Spark (free) plan backend.
//
// Spark does not allow Cloud Functions, so the business logic that used to
// live in functions/src/service.js runs here, directly against Firestore.
// Security is enforced by firestore.rules; the checks below give users
// friendly error messages and keep the data consistent.
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

class ApiException implements Exception {
  ApiException(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => message;
}

Never _fail(String code, String message) => throw ApiException(code, message);

const categories = [
  'Утас',
  'Түрийвч',
  'Түлхүүр',
  'Бичиг баримт',
  'Цүнх',
  'Электрон төхөөрөмж',
  'Бусад',
];
const districts = [
  'Баянгол',
  'Баянзүрх',
  'Сүхбаатар',
  'Сонгинохайрхан',
  'Хан-Уул',
  'Чингэлтэй',
  'Багануур',
  'Багахангай',
  'Налайх',
];

String _text(Object? v, String label, [int min = 1, int max = 2000]) {
  if (v is! String || v.trim().length < min || v.trim().length > max) {
    _fail('invalid-argument', '$label: $min–$max тэмдэгт оруулна уу.');
  }
  return v.trim();
}

final _idPattern = RegExp(r'^[\w-]+$');
String _id(Object? v) {
  final s = _text(v, 'Дугаар', 1, 150);
  if (!_idPattern.hasMatch(s)) {
    _fail('invalid-argument', 'Дугаарын формат буруу.');
  }
  return s;
}

final _wordPattern = RegExp(r'[\p{L}\p{N}]+', unicode: true);
List<String> words(Object? v) => _wordPattern
    .allMatches((v ?? '').toString().toLowerCase())
    .map((m) => m.group(0)!)
    .where((w) => w.length >= 3)
    .toList();

List<String> tokens(List<String> values) {
  final out = <String>{};
  for (final w in values.expand(words)) {
    out.add(w);
    final n = w.length < 30 ? w.length : 30;
    for (var i = 3; i <= n; i++) {
      out.add(w.substring(0, i));
    }
  }
  return out.toList();
}

int _millis(Object? v) => v is Timestamp
    ? v.millisecondsSinceEpoch
    : v is DateTime
    ? v.millisecondsSinceEpoch
    : DateTime.tryParse(v?.toString() ?? '')?.millisecondsSinceEpoch ?? 0;

bool _shares(String a, String b) {
  final s = words(b).toSet();
  return words(a).any(s.contains);
}

Map<String, dynamic> score(Map<String, dynamic> a, Map<String, dynamic> b) {
  final breakdown = {
    'category': a['category'] == b['category'] ? 30 : 0,
    'location':
        _shares(
          '${a['district']} ${a['placeName']}',
          '${b['district']} ${b['placeName']}',
        )
        ? 30
        : 0,
    'date':
        (_millis(a['eventDate']) - _millis(b['eventDate'])).abs() <=
            3 * 86400000
        ? 20
        : 0,
    'keyword': _shares('${a['title']}', '${b['title']}') ? 20 : 0,
  };
  return {
    'score': breakdown.values.fold<int>(0, (s, v) => s + v),
    'breakdown': breakdown,
  };
}

bool expired(Map<String, dynamic> i, [DateTime? now]) =>
    ['open', 'claimed'].contains(i['status']) &&
    _millis(i['updatedAt'] ?? i['createdAt']) <=
        (now ?? DateTime.now()).millisecondsSinceEpoch - 30 * 86400000;

final _datePattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');
DateTime _utcDate(String d) => DateTime.parse('${d}T00:00:00Z');
void _range(Map<String, dynamic> p) {
  for (final k in ['from', 'to']) {
    final v = p[k];
    if (v == null || v == '') continue;
    if (v is! String ||
        !_datePattern.hasMatch(v) ||
        DateTime.tryParse('${v}T00:00:00Z') == null ||
        _utcDate(v).toIso8601String().substring(0, 10) != v) {
      _fail('invalid-argument', 'Огнооны формат буруу.');
    }
  }
  final from = p['from'], to = p['to'];
  if (from is String &&
      to is String &&
      from.isNotEmpty &&
      to.isNotEmpty &&
      from.compareTo(to) > 0) {
    _fail('invalid-argument', 'Огнооны дараалал буруу.');
  }
}

final _filePattern = RegExp(r'^[-\w]+\.(jpg|png)$');
List<String> _media(Object? v, String uid, String doc, String kind, int max) {
  if (v == null) return [];
  if (v is! List || v.length > max || v.toSet().length != v.length) {
    _fail('invalid-argument', 'Зургийн тоо буруу.');
  }
  final prefix = '$kind/$uid/$doc/';
  for (final path in v) {
    if (path is! String ||
        !path.startsWith(prefix) ||
        !_filePattern.hasMatch(path.substring(prefix.length))) {
      _fail('permission-denied', 'Зөвхөн өөрийн зураг хавсаргана.');
    }
  }
  return List<String>.from(v);
}

/// Converts Firestore values to the JSON shape the Cloud Function returned
/// (timestamps as ISO-8601 UTC strings).
Object? encode(Object? v) {
  if (v is Timestamp) return v.toDate().toUtc().toIso8601String();
  if (v is DateTime) return v.toUtc().toIso8601String();
  if (v is List) return v.map(encode).toList();
  if (v is Map) {
    return {for (final e in v.entries) e.key.toString(): encode(e.value)};
  }
  return v;
}

typedef JsonDoc = DocumentSnapshot<Map<String, dynamic>>;
typedef JsonMap = Map<String, dynamic>;

class BackendActor {
  BackendActor(this.uid, this.admin);
  final String uid;
  final bool admin;
}

class Backend {
  Backend([FirebaseFirestore? db, FirebaseAuth? auth])
    : _dbOverride = db,
      _authOverride = auth;
  static Backend shared = Backend();
  final FirebaseFirestore? _dbOverride;
  final FirebaseAuth? _authOverride;
  FirebaseFirestore get db => _dbOverride ?? FirebaseFirestore.instance;
  FirebaseAuth get _auth => _authOverride ?? FirebaseAuth.instance;

  String? _adminUid;
  bool _adminValue = false;

  Future<BackendActor?> _actor() async {
    final u = _auth.currentUser;
    if (u == null) return null;
    if (_adminUid != u.uid) {
      try {
        final t = await u.getIdTokenResult();
        _adminValue = t.claims?['admin'] == true;
      } catch (_) {
        _adminValue = false;
      }
      _adminUid = u.uid;
    }
    return BackendActor(u.uid, _adminValue);
  }

  String _uid(BackendActor? a) {
    if (a == null) _fail('unauthenticated', 'Нэвтэрнэ үү.');
    return a.uid;
  }

  void _admin(BackendActor? a) {
    _uid(a);
    if (!a!.admin) _fail('permission-denied', 'Админы эрх шаардлагатай.');
  }

  Timestamp _time() => Timestamp.now();
  DocumentReference<JsonMap> _ref(String c, Object? id) =>
      db.collection(c).doc(_id(id));
  CollectionReference<JsonMap> _col(String c) => db.collection(c);

  JsonMap _data(JsonDoc s) {
    if (!s.exists) _fail('not-found', 'Мэдээлэл олдсонгүй.');
    return {'id': s.id, ...s.data()!};
  }

  static const _publicKeys = [
    'id',
    'ownerId',
    'type',
    'title',
    'description',
    'category',
    'district',
    'placeName',
    'eventDate',
    'createdAt',
    'updatedAt',
    'status',
    'isHidden',
    'imagePaths',
    'verifiedClaimId',
    'returnedAt',
  ];
  JsonMap _publicItem(JsonMap i) => {
    for (final k in _publicKeys)
      if (i.containsKey(k)) k: i[k],
  };

  void _audit(
    Transaction tx,
    String actor,
    String action,
    String targetId, [
    JsonMap extra = const {},
  ]) => tx.set(_col('auditLogs').doc(), {
    'actorId': actor,
    'action': action,
    'targetId': targetId,
    ...extra,
    'createdAt': _time(),
  });

  JsonMap _notification(
    String actor,
    String recipientId,
    String type,
    String title,
    String body,
    String refType,
    String refId,
  ) => {
    'actorId': actor,
    'recipientId': recipientId,
    'type': type,
    'title': title,
    'body': body,
    'refType': refType,
    'refId': refId,
    'isRead': false,
    'createdAt': _time(),
  };

  void _notify(
    Transaction tx,
    String actor,
    String recipientId,
    String type,
    String title,
    String body,
    String refType,
    String refId,
  ) => tx.set(
    _col('notifications').doc(),
    _notification(actor, recipientId, type, title, body, refType, refId),
  );

  String _lockId(String claimantId, String itemId) =>
      _id('${claimantId}_$itemId');
  void _setLock(Transaction tx, JsonMap c, bool active) =>
      tx.set(_ref('claimLocks', _lockId(c['claimantId'], c['itemId'])), {
        'claimId': c['id'],
        'claimantId': c['claimantId'],
        'itemId': c['itemId'],
        'active': active,
      });

  void _visible(JsonMap i) {
    if (i['isHidden'] == true || i['isDeleted'] == true) {
      _fail('failed-precondition', 'Зар нуугдсан эсвэл устсан.');
    }
  }

  ({JsonMap fields, String secretDetail}) _input(
    JsonMap p,
    String uid,
    String itemId,
  ) {
    if (!['lost', 'found'].contains(p['type'])) {
      _fail('invalid-argument', 'Зарын төрөл буруу.');
    }
    final eventDate = _text(p['eventDate'], 'Огноо', 10, 10);
    _range({'from': eventDate});
    final today = DateTime.now()
        .toUtc()
        .add(const Duration(hours: 8))
        .toIso8601String()
        .substring(0, 10);
    if (eventDate.compareTo(today) > 0 ||
        eventDate.compareTo('2000-01-01') < 0) {
      _fail('invalid-argument', 'Огноо буруу.');
    }
    if (!categories.contains(p['category']) ||
        !districts.contains(p['district'])) {
      _fail('invalid-argument', 'Ангилал эсвэл дүүрэг буруу.');
    }
    final v = <String, dynamic>{
      'type': p['type'],
      'title': _text(p['title'], 'Нэр', 2, 120),
      'description': _text(p['description'], 'Тайлбар', 5, 2000),
      'category': _text(p['category'], 'Ангилал', 1, 80),
      'district': _text(p['district'], 'Дүүрэг', 1, 80),
      'placeName': _text(p['placeName'], 'Газрын нэр', 2, 120),
      'eventDate': Timestamp.fromDate(_utcDate(eventDate)),
      'imagePaths': _media(p['imagePaths'], uid, itemId, 'items', 5),
    };
    v['searchTokens'] = tokens([v['title'], v['description']]);
    return (
      fields: v,
      secretDetail: _text(p['secretDetail'], 'Нууц онцлог', 3, 1000),
    );
  }

  Future<JsonMap> createItem(BackendActor? a, JsonMap p) async {
    final uid = _uid(a), itemId = _id(p['id']), v = _input(p, uid, itemId);
    final profile = await _ref('privateProfiles', uid).get();
    if (!profile.exists) {
      _fail('failed-precondition', 'Профайлаа гүйцээнэ үү.');
    }
    await db.runTransaction((tx) async {
      tx.set(_ref('items', itemId), {
        ...v.fields,
        'ownerId': uid,
        'status': 'open',
        'isHidden': false,
        'isDeleted': false,
        'pendingCount': 0,
        'disputeCount': 0,
        'verifiedClaimId': null,
        'createdAt': _time(),
        'updatedAt': _time(),
      });
      tx.set(_ref('itemSecrets', itemId), {
        'ownerId': uid,
        'secretDetail': v.secretDetail,
        'createdAt': _time(),
      });
      _audit(tx, uid, 'item.create', itemId);
    });
    _matchNotificationsQuietly(itemId);
    return {'id': itemId};
  }

  Future<JsonMap> updateItem(BackendActor? a, JsonMap p) async {
    final uid = _uid(a), id = _id(p['id']), v = _input(p, uid, id);
    await db.runTransaction((tx) async {
      final i = _data(await tx.get(_ref('items', id)));
      if (i['ownerId'] != uid) {
        _fail('permission-denied', 'Зөвхөн өөрийн зарыг засна.');
      }
      _visible(i);
      if (!['open', 'claimed'].contains(i['status']) ||
          i['type'] != p['type'] ||
          expired(i)) {
        _fail('failed-precondition', 'Баталгаажаагүй идэвхтэй зарыг засна.');
      }
      tx.update(_ref('items', id), {...v.fields, 'updatedAt': _time()});
      tx.set(_ref('itemSecrets', id), {
        'ownerId': uid,
        'secretDetail': v.secretDetail,
        'updatedAt': _time(),
      }, SetOptions(merge: true));
      _audit(tx, uid, 'item.update', id);
    });
    _matchNotificationsQuietly(id);
    return {'ok': true};
  }

  Future<JsonMap> deleteItem(BackendActor? a, JsonMap p) async {
    final uid = _uid(a), id = _id(p['id']);
    final claims = await _col('claims')
        .where('itemId', isEqualTo: id)
        .where('ownerId', isEqualTo: uid)
        .get();
    final active = claims.docs.any(
      (d) => ['pending', 'verified', 'disputed'].contains(d.data()['status']),
    );
    await db.runTransaction((tx) async {
      final i = _data(await tx.get(_ref('items', id)));
      if (i['ownerId'] != uid) {
        _fail('permission-denied', 'Өөрийн зарыг устгана.');
      }
      if (active ||
          ['verified', 'returned'].contains(i['status']) ||
          (i['disputeCount'] ?? 0) > 0) {
        _fail(
          'failed-precondition',
          'Идэвхтэй нэхэмжлэл, хүлээлцсэн түүхтэй зарыг устгахгүй.',
        );
      }
      tx.update(_ref('items', id), {
        'isHidden': true,
        'isDeleted': true,
        'updatedAt': _time(),
      });
      _audit(tx, uid, 'item.delete', id);
    });
    return {'ok': true};
  }

  Future<JsonMap> getItem(BackendActor? a, JsonMap p) async {
    final JsonMap i;
    try {
      i = _data(await _ref('items', p['id']).get());
    } on FirebaseException catch (e) {
      if (e.code == 'permission-denied') _fail('not-found', 'Зар олдсонгүй.');
      rethrow;
    }
    final owner = a?.uid == i['ownerId'], admin = a?.admin == true;
    if ((i['isHidden'] == true || i['isDeleted'] == true) && !owner && !admin) {
      _fail('not-found', 'Зар олдсонгүй.');
    }
    final r = <String, dynamic>{'item': _publicItem(i)};
    if (owner || admin) {
      r['secretDetail'] =
          (await _ref('itemSecrets', i['id']).get()).data()?['secretDetail'] ??
          '';
    }
    return r;
  }

  Future<JsonMap> listItems(BackendActor? a, JsonMap p) async {
    _range(p);
    Query<JsonMap> q = _col('items');
    final ownerOnly = p['ownerOnly'] == true, adminList = p['admin'] == true;
    final status = (p['status'] as String?)?.isNotEmpty == true
        ? p['status'] as String
        : null;
    if (ownerOnly) {
      final uid = _uid(a);
      await _expireOwn(uid);
      q = q.where('ownerId', isEqualTo: uid);
    } else if (adminList) {
      _admin(a);
    } else {
      q = q
          .where('isHidden', isEqualTo: false)
          .where(
            'status',
            whereIn: status != null
                ? [status]
                : ['open', 'claimed', 'verified'],
          );
    }
    if ((ownerOnly || adminList) && status != null && status != 'hidden') {
      q = q.where('status', isEqualTo: status);
    }
    for (final k in ['type', 'category', 'district']) {
      final v = p[k];
      if (v != null && v != '') q = q.where(k, isEqualTo: _text(v, k, 1, 80));
    }
    final terms = words(_text(p['query'] ?? '', 'Хайлт', 0, 160));
    if (terms.isNotEmpty) {
      q = q.where('searchTokens', arrayContains: terms.first);
    }
    final from = p['from'], to = p['to'];
    if (from is String && from.isNotEmpty) {
      q = q.where(
        'eventDate',
        isGreaterThanOrEqualTo: Timestamp.fromDate(_utcDate(from)),
      );
    }
    if (to is String && to.isNotEmpty) {
      q = q.where(
        'eventDate',
        isLessThanOrEqualTo: Timestamp.fromDate(_utcDate(to)),
      );
    }
    if ((from is String && from.isNotEmpty) ||
        (to is String && to.isNotEmpty)) {
      q = q.orderBy('eventDate', descending: true);
    }
    q = q
        .orderBy('createdAt', descending: true)
        .orderBy(FieldPath.documentId, descending: true);
    final cursor = p['cursor'];
    if (cursor is String && cursor.isNotEmpty) {
      final cur = await _ref('items', cursor).get();
      if (cur.exists) q = q.startAfterDocument(cur);
    }
    final limit = ((p['limit'] as num?)?.toInt() ?? 20).clamp(1, 50);
    final rows = <JsonMap>[];
    JsonDoc? last;
    var more = false, count = 0;
    while (rows.length < limit && count < 2000) {
      final batch = await q.limit(100).get();
      if (batch.docs.isEmpty) {
        more = false;
        break;
      }
      var used = 0;
      for (final doc in batch.docs) {
        last = doc;
        count++;
        used++;
        final i = {'id': doc.id, ...doc.data()};
        if (i['isDeleted'] == true ||
            (status == 'hidden' && i['isHidden'] != true) ||
            (!ownerOnly && !adminList && expired(i))) {
          continue;
        }
        final ts =
            (i['searchTokens'] as List?)?.cast<String>() ??
            tokens(['${i['title']}', '${i['description']}']);
        if (terms.every(ts.contains)) rows.add(_publicItem(i));
        if (rows.length >= limit) break;
      }
      more = used < batch.docs.length || batch.docs.length == 100;
      if (rows.length >= limit || batch.docs.length < 100) break;
      q = q.startAfterDocument(last!);
    }
    return {'items': rows, 'cursor': more ? last?.id : null, 'hasMore': more};
  }

  Future<JsonMap> _contact(String uid) async {
    final v = (await _ref('privateProfiles', uid).get()).data() ?? {};
    return {
      'name': v['name'] ?? '',
      'email': v['email'] ?? '',
      'phone': v['phone'] ?? '',
    };
  }

  Future<JsonMap> createClaim(BackendActor? a, JsonMap p) async {
    final uid = _uid(a),
        claimId = _id(p['id']),
        itemId = _id(p['itemId']),
        answer = _text(p['answer'], 'Нууц хариулт', 10, 500),
        contents = _text(p['contents'] ?? '', 'Нэмэлт тайлбар', 0, 300),
        proofPaths = _media(p['proofPaths'], uid, claimId, 'claims', 3),
        lr = _ref('claimLocks', _lockId(uid, itemId));
    final profile = await _ref('privateProfiles', uid).get();
    if (!profile.exists) {
      _fail('failed-precondition', 'Профайлаа гүйцээнэ үү.');
    }
    final contact = await _contact(uid);
    await db.runTransaction((tx) async {
      final is_ = await tx.get(_ref('items', itemId));
      final ls = await tx.get(lr);
      final i = _data(is_);
      _visible(i);
      if (i['type'] != 'found' ||
          i['ownerId'] == uid ||
          !['open', 'claimed'].contains(i['status']) ||
          expired(i) ||
          i['verifiedClaimId'] != null) {
        _fail('failed-precondition', 'Энэ зарыг нэхэмжлэх боломжгүй.');
      }
      if (ls.data()?['active'] == true) {
        _fail('already-exists', 'Идэвхтэй нэхэмжлэл байна.');
      }
      final pending = (i['pendingCount'] as num?)?.toInt() ?? 0;
      if (pending >= 50) {
        _fail('resource-exhausted', 'Олон нэхэмжлэл ирсэн байна.');
      }
      final c = {'id': claimId, 'itemId': i['id'], 'claimantId': uid};
      tx.set(_ref('claims', claimId), {
        'itemId': i['id'],
        'itemTitle': i['title'],
        'ownerId': i['ownerId'],
        'claimantId': uid,
        'answer': answer,
        'contents': contents,
        'proofPaths': proofPaths,
        'status': 'pending',
        'createdAt': _time(),
        'updatedAt': _time(),
      });
      tx.set(_ref('claimContacts', claimId), {
        'ownerId': i['ownerId'],
        'claimantId': uid,
        'claimant': contact,
      });
      _setLock(tx, c, true);
      tx.update(is_.reference, {
        'pendingCount': pending + 1,
        'status': 'claimed',
        'updatedAt': _time(),
      });
      _notify(
        tx,
        uid,
        i['ownerId'],
        'claim_received',
        'Шинэ нэхэмжлэл',
        i['title'],
        'claim',
        claimId,
      );
      _audit(tx, uid, 'claim.create', claimId);
    });
    return {'id': claimId};
  }

  Future<JsonMap> getClaim(BackendActor? a, JsonMap p) async {
    final uid = _uid(a);
    final JsonMap c;
    try {
      c = _data(await _ref('claims', p['id']).get());
    } on FirebaseException catch (e) {
      if (e.code == 'permission-denied') {
        _fail('permission-denied', 'Нэхэмжлэлд хандах эрхгүй.');
      }
      rethrow;
    }
    if (uid != c['ownerId'] && uid != c['claimantId'] && !a!.admin) {
      _fail('permission-denied', 'Нэхэмжлэлд хандах эрхгүй.');
    }
    final i = _data(await _ref('items', c['itemId']).get());
    final r = <String, dynamic>{'claim': c, 'item': _publicItem(i)};
    if (uid == c['ownerId'] || a!.admin) {
      r['secretDetail'] =
          (await _ref('itemSecrets', i['id']).get()).data()?['secretDetail'] ??
          '';
    }
    if (c['status'] == 'verified' &&
        i['verifiedClaimId'] == c['id'] &&
        ['verified', 'returned'].contains(i['status']) &&
        i['isHidden'] != true &&
        [c['ownerId'], c['claimantId']].contains(uid)) {
      final v = (await _ref('claimContacts', c['id']).get()).data() ?? {};
      JsonMap pick(Object? x) {
        final m = (x as Map?) ?? {};
        return {
          'name': m['name'] ?? '',
          'email': m['email'] ?? '',
          'phone': m['phone'] ?? '',
        };
      }

      r['contacts'] = {
        'owner': pick(v['owner']),
        'claimant': pick(v['claimant']),
      };
    }
    return r;
  }

  void _verify(
    Transaction tx,
    JsonMap c,
    JsonMap i,
    List<JsonMap> pending,
    String actor,
    JsonMap ownerContact,
  ) {
    tx.update(_ref('claims', c['id']), {
      'status': 'verified',
      'decisionReason': '',
      'updatedAt': _time(),
    });
    tx.set(_ref('claimContacts', c['id']), {
      'ownerId': c['ownerId'],
      'claimantId': c['claimantId'],
      'owner': ownerContact,
    }, SetOptions(merge: true));
    _setLock(tx, c, true);
    tx.update(_ref('items', i['id']), {
      'status': 'verified',
      'verifiedClaimId': c['id'],
      'pendingCount': 0,
      'updatedAt': _time(),
    });
    for (final x in pending) {
      if (x['id'] == c['id']) continue;
      tx.update(_ref('claims', x['id']), {
        'status': 'rejected',
        'decisionReason': 'Өөр нэхэмжлэл баталгаажсан.',
        'updatedAt': _time(),
      });
      _setLock(tx, x, false);
      _notify(
        tx,
        actor,
        x['claimantId'],
        'claim_rejected',
        'Нэхэмжлэл татгалзагдлаа',
        'Өөр эзэмшигч баталгаажсан.',
        'claim',
        x['id'],
      );
    }
    for (final u in {c['ownerId'] as String, c['claimantId'] as String}) {
      _notify(
        tx,
        actor,
        u,
        'claim_verified',
        'Нэхэмжлэл баталгаажлаа',
        i['title'],
        'claim',
        c['id'],
      );
    }
    _audit(tx, actor, 'claim.verify', c['id']);
  }

  /// Pending claims of an item. Owners must filter by ownerId so the query
  /// satisfies the security rules.
  Future<List<DocumentReference<JsonMap>>> _pendingRefs(
    String itemId,
    String? ownerId,
  ) async {
    Query<JsonMap> q = _col('claims').where('itemId', isEqualTo: itemId);
    if (ownerId != null) q = q.where('ownerId', isEqualTo: ownerId);
    final all = await q.get();
    return all.docs
        .where((d) => d.data()['status'] == 'pending')
        .map((d) => d.reference)
        .toList();
  }

  Future<List<JsonMap>> _txPending(
    Transaction tx,
    List<DocumentReference<JsonMap>> refs,
  ) async {
    final out = <JsonMap>[];
    for (final r in refs) {
      final s = await tx.get(r);
      if (s.exists && s.data()!['status'] == 'pending') out.add(_data(s));
    }
    return out;
  }

  Future<JsonMap> decide(BackendActor? a, JsonMap p) async {
    final uid = _uid(a),
        approve = p['approve'] == true,
        reason = approve ? '' : _text(p['reason'], 'Шалтгаан', 5, 300);
    final first = _data(await _ref('claims', p['id']).get());
    if (first['ownerId'] != uid) {
      _fail('permission-denied', 'Зар эзэмшигч шийдвэрлэнэ.');
    }
    final refs = await _pendingRefs(first['itemId'], uid);
    final ownerContact = approve ? await _contact(uid) : <String, dynamic>{};
    await db.runTransaction((tx) async {
      final c = _data(await tx.get(_ref('claims', p['id'])));
      final i = _data(await tx.get(_ref('items', c['itemId'])));
      final pending = await _txPending(tx, refs);
      _visible(i);
      if (c['status'] != 'pending' ||
          !['open', 'claimed'].contains(i['status']) ||
          i['verifiedClaimId'] != null ||
          expired(i)) {
        _fail('failed-precondition', 'Энэ хүсэлтийг шийдвэрлэх боломжгүй.');
      }
      if (approve) {
        _verify(tx, c, i, pending, uid, ownerContact);
      } else {
        tx.update(_ref('claims', c['id']), {
          'status': 'rejected',
          'decisionReason': reason,
          'updatedAt': _time(),
        });
        _setLock(tx, c, false);
        final n = pending.length;
        tx.update(_ref('items', i['id']), {
          'pendingCount': n - 1 < 0 ? 0 : n - 1,
          'status': n > 1 ? 'claimed' : 'open',
          'updatedAt': _time(),
        });
        _notify(
          tx,
          uid,
          c['claimantId'],
          'claim_rejected',
          'Нэхэмжлэл татгалзагдлаа',
          reason,
          'claim',
          c['id'],
        );
        _audit(tx, uid, 'claim.reject', c['id'], {'reason': reason});
      }
    });
    return {'ok': true};
  }

  Future<JsonMap> withdraw(BackendActor? a, JsonMap p) async {
    final uid = _uid(a);
    await db.runTransaction((tx) async {
      final c = _data(await tx.get(_ref('claims', p['id'])));
      final i = _data(await tx.get(_ref('items', c['itemId'])));
      if (c['claimantId'] != uid) {
        _fail('permission-denied', 'Өөрийн хүсэлтийг буцаана.');
      }
      if (c['status'] != 'pending') {
        _fail('failed-precondition', 'Зөвхөн хүлээгдэж буй хүсэлтийг буцаана.');
      }
      final n0 = ((i['pendingCount'] as num?)?.toInt() ?? 1) - 1;
      final n = n0 < 0 ? 0 : n0;
      tx.update(_ref('claims', c['id']), {
        'status': 'withdrawn',
        'updatedAt': _time(),
      });
      _setLock(tx, c, false);
      tx.update(_ref('items', i['id']), {
        'pendingCount': n,
        'status': i['status'] == 'claimed'
            ? (n > 0 ? 'claimed' : 'open')
            : i['status'],
        'updatedAt': _time(),
      });
      _notify(
        tx,
        uid,
        c['ownerId'],
        'claim_withdrawn',
        'Нэхэмжлэл буцаагдлаа',
        i['title'],
        'claim',
        c['id'],
      );
      _audit(tx, uid, 'claim.withdraw', c['id']);
    });
    return {'ok': true};
  }

  Future<JsonMap> handover(BackendActor? a, JsonMap p) async {
    final uid = _uid(a),
        place = _text(p['place'], 'Уулзах газар', 3, 120),
        note = _text(p['note'] ?? '', 'Тайлбар', 0, 200),
        meetAt = DateTime.tryParse(p['meetAt']?.toString() ?? '');
    if (meetAt == null || !meetAt.isAfter(DateTime.now())) {
      _fail('invalid-argument', 'Ирээдүйн цаг сонгоно уу.');
    }
    await db.runTransaction((tx) async {
      final c = _data(await tx.get(_ref('claims', p['id'])));
      final i = _data(await tx.get(_ref('items', c['itemId'])));
      if (c['ownerId'] != uid) {
        _fail('permission-denied', 'Зар эзэмшигч товлоно.');
      }
      _visible(i);
      if (c['status'] != 'verified' ||
          i['status'] != 'verified' ||
          i['verifiedClaimId'] != c['id'] ||
          c['handover'] != null) {
        _fail('failed-precondition', 'Уулзалт товлох боломжгүй.');
      }
      tx.update(_ref('claims', c['id']), {
        'handover': {
          'place': place,
          'note': note,
          'meetAt': Timestamp.fromDate(meetAt),
        },
        'updatedAt': _time(),
      });
      _notify(
        tx,
        uid,
        c['claimantId'],
        'handover',
        'Хүлээлцэх уулзалт товлогдлоо',
        place,
        'claim',
        c['id'],
      );
      _audit(tx, uid, 'handover.schedule', c['id']);
    });
    return {'ok': true};
  }

  Future<JsonMap> returned(BackendActor? a, JsonMap p) async {
    final uid = _uid(a);
    await db.runTransaction((tx) async {
      final i = _data(await tx.get(_ref('items', p['id'])));
      if (i['ownerId'] != uid) {
        _fail('permission-denied', 'Зар эзэмшигч тэмдэглэнэ.');
      }
      _visible(i);
      if (i['status'] != 'verified' || i['verifiedClaimId'] == null) {
        _fail('failed-precondition', 'Баталгаажсан нэхэмжлэл шаардлагатай.');
      }
      final c = _data(await tx.get(_ref('claims', i['verifiedClaimId'])));
      if (c['status'] != 'verified' || c['itemId'] != i['id']) {
        _fail('failed-precondition', 'Нэхэмжлэл тохирохгүй.');
      }
      tx.update(_ref('items', i['id']), {
        'status': 'returned',
        'returnedAt': _time(),
        'updatedAt': _time(),
      });
      for (final u in {uid, c['claimantId'] as String}) {
        _notify(
          tx,
          uid,
          u,
          'item_returned',
          'Эд зүйл буцаан олгогдлоо',
          i['title'],
          'claim',
          c['id'],
        );
      }
      _audit(tx, uid, 'item.return', i['id']);
    });
    return {'ok': true};
  }

  Future<JsonMap> dispute(BackendActor? a, JsonMap p) async {
    final uid = _uid(a),
        claimId = _id(p['claimId']),
        reason = _text(p['reason'], 'Маргааны үндэслэл', 10, 2000),
        proofPaths = _media(p['proofPaths'], uid, claimId, 'claims', 3);
    final existing = await _ref('disputes', claimId).get();
    if (existing.exists) {
      _fail('failed-precondition', 'Маргаан үүсгэх боломжгүй.');
    }
    await db.runTransaction((tx) async {
      final c = _data(await tx.get(_ref('claims', claimId)));
      final i = _data(await tx.get(_ref('items', c['itemId'])));
      if (c['claimantId'] != uid) {
        _fail('permission-denied', 'Өөрийн хүсэлтэд маргана.');
      }
      if (c['status'] != 'rejected' ||
          i['isDeleted'] == true ||
          i['status'] == 'returned') {
        _fail('failed-precondition', 'Маргаан үүсгэх боломжгүй.');
      }
      tx.set(_ref('disputes', c['id']), {
        'claimId': c['id'],
        'itemId': i['id'],
        'itemTitle': i['title'],
        'ownerId': i['ownerId'],
        'openedBy': uid,
        'reason': reason,
        'proofPaths': proofPaths,
        'status': 'open',
        'createdAt': _time(),
      });
      tx.update(_ref('claims', c['id']), {
        'status': 'disputed',
        'updatedAt': _time(),
      });
      _setLock(tx, c, true);
      tx.update(_ref('items', i['id']), {
        'disputeCount': ((i['disputeCount'] as num?)?.toInt() ?? 0) + 1,
        'updatedAt': _time(),
      });
      _audit(tx, uid, 'dispute.create', c['id']);
    });
    return {'id': claimId};
  }

  Future<JsonMap> resolve(BackendActor? a, JsonMap p) async {
    _admin(a);
    final uid = a!.uid,
        approve = p['approve'] == true,
        note = _text(p['note'], 'Шийдвэрийн үндэслэл', 10, 2000);
    final d0 = _data(await _ref('disputes', p['id']).get());
    final c0 = _data(await _ref('claims', d0['claimId']).get());
    final refs = await _pendingRefs(c0['itemId'], null);
    final ownerContact = approve
        ? await _contact(c0['ownerId'])
        : <String, dynamic>{};
    await db.runTransaction((tx) async {
      final d = _data(await tx.get(_ref('disputes', p['id'])));
      final c = _data(await tx.get(_ref('claims', d['claimId'])));
      final i = _data(await tx.get(_ref('items', c['itemId'])));
      final pending = await _txPending(tx, refs);
      final previous =
          i['verifiedClaimId'] != null && i['verifiedClaimId'] != c['id']
          ? _data(await tx.get(_ref('claims', i['verifiedClaimId'])))
          : null;
      if (d['status'] != 'open' || c['status'] != 'disputed') {
        _fail('failed-precondition', 'Маргаан шийдвэрлэгдсэн.');
      }
      if (approve) {
        _visible(i);
        if (!['open', 'claimed', 'verified'].contains(i['status'])) {
          _fail('failed-precondition', 'Хаагдсан зарт эзэмшигч солихгүй.');
        }
        if (previous != null) {
          tx.update(_ref('claims', previous['id']), {
            'status': 'rejected',
            'decisionReason': note,
            'updatedAt': _time(),
          });
          _setLock(tx, previous, false);
          _notify(
            tx,
            uid,
            previous['claimantId'],
            'claim_rejected',
            'Баталгаажуулалт цуцлагдлаа',
            note,
            'claim',
            previous['id'],
          );
          _audit(tx, uid, 'claim.revoke', previous['id'], {'note': note});
        }
        _verify(tx, c, i, pending, uid, ownerContact);
      } else {
        tx.update(_ref('claims', c['id']), {
          'status': 'rejected',
          'decisionReason': note,
          'updatedAt': _time(),
        });
        _setLock(tx, c, false);
      }
      tx.update(_ref('disputes', d['id']), {
        'status': 'resolved',
        'decision': approve ? 'approve_claimant' : 'uphold_rejection',
        'note': note,
        'resolvedBy': uid,
        'resolvedAt': _time(),
      });
      final dc = ((i['disputeCount'] as num?)?.toInt() ?? 1) - 1;
      tx.update(_ref('items', i['id']), {
        'disputeCount': dc < 0 ? 0 : dc,
        'updatedAt': _time(),
      });
      for (final u in {c['ownerId'] as String, c['claimantId'] as String}) {
        _notify(
          tx,
          uid,
          u,
          'dispute_resolved',
          'Маргаан шийдвэрлэгдлээ',
          note,
          'claim',
          c['id'],
        );
      }
      _audit(tx, uid, 'dispute.resolve', d['id'], {
        'note': note,
        'approve': approve,
      });
    });
    return {'ok': true};
  }

  Future<JsonMap> _list(
    BackendActor? a,
    JsonMap p,
    String collection,
    String? field,
  ) async {
    final uid = _uid(a);
    Query<JsonMap> q = _col(collection);
    if (field != null) {
      q = q.where(field, isEqualTo: uid);
    } else {
      _admin(a);
    }
    final status = p['status'];
    if (status is String && status.isNotEmpty) {
      q = q.where('status', isEqualTo: status);
    }
    if (collection == 'notifications' && p['unread'] == true) {
      q = q.where('isRead', isEqualTo: false);
    }
    q = q.orderBy('createdAt', descending: true);
    final cursor = p['cursor'];
    if (cursor is String && cursor.isNotEmpty) {
      final cur = await _ref(collection, cursor).get();
      if (cur.exists) q = q.startAfterDocument(cur);
    }
    final rows = await q.limit(30).get();
    return {
      'rows': rows.docs.map(_data).toList(),
      'cursor': rows.docs.length == 30 ? rows.docs.last.id : null,
    };
  }

  Future<List<JsonMap>> _candidates(String type) async {
    final all = await _col('items')
        .where('isHidden', isEqualTo: false)
        .where('type', isEqualTo: type == 'lost' ? 'found' : 'lost')
        .where('status', whereIn: ['open', 'claimed'])
        .get();
    return all.docs
        .map(_data)
        .where((i) => i['isDeleted'] != true && !expired(i))
        .toList();
  }

  Future<JsonMap> matches(BackendActor? a, JsonMap p) async {
    final uid = _uid(a);
    final source = _data(await _ref('items', p['id']).get());
    if (source['ownerId'] != uid && !a!.admin) {
      _fail('permission-denied', 'Өөрийн зарын тохирлыг харна.');
    }
    _visible(source);
    final rows =
        (await _candidates(source['type']))
            .map((i) => {'item': _publicItem(i), ...score(source, i)})
            .where((r) => (r['score'] as int) > 0)
            .toList()
          ..sort((x, y) {
            final s = (y['score'] as int).compareTo(x['score'] as int);
            return s != 0
                ? s
                : ((x['item'] as Map)['id'] as String).compareTo(
                    (y['item'] as Map)['id'] as String,
                  );
          });
    final cursor = p['cursor'];
    var start = 0;
    if (cursor is String && cursor.isNotEmpty) {
      start = rows.indexWhere((r) => (r['item'] as Map)['id'] == cursor) + 1;
      if (start < 0) start = 0;
    }
    final end = start + 30 < rows.length ? start + 30 : rows.length;
    return {
      'matches': rows.sublist(start, end),
      'cursor': start + 30 < rows.length
          ? (rows[start + 29]['item'] as Map)['id']
          : null,
    };
  }

  /// Replaces the `matchNewItems` Firestore trigger: notifies owners of
  /// matching items (score ≥ 60). Runs in the background; failures are
  /// ignored so they never block saving an item.
  void _matchNotificationsQuietly(String itemId) {
    matchNotifications(itemId).catchError((Object _) {});
  }

  Future<void> matchNotifications(String itemId) async {
    final uid = _auth.currentUser?.uid;
    if (uid == null) return;
    final s = await _ref('items', itemId).get();
    if (!s.exists) return;
    final i = _data(s);
    if (i['isHidden'] == true ||
        i['isDeleted'] == true ||
        !['open', 'claimed'].contains(i['status']) ||
        expired(i)) {
      return;
    }
    final writes = <Future<void>>[];
    for (final other in await _candidates(i['type'])) {
      if (other['ownerId'] == i['ownerId'] ||
          (score(i, other)['score'] as int) < 60) {
        continue;
      }
      final ids = [i['id'] as String, other['id'] as String]..sort();
      for (final (target, src) in [(i, other), (other, i)]) {
        final key = _id(
          'm_${base64Url.encode(utf8.encode('${ids.join('|')}|${target['ownerId']}')).replaceAll('=', '')}',
        );
        // Deterministic id: a second attempt is treated as an update and
        // rejected by the rules, which keeps the notification unique.
        writes.add(
          _ref('notifications', key)
              .set(
                _notification(
                  uid,
                  target['ownerId'],
                  'match',
                  'Тохирох шинэ зар',
                  src['title'],
                  'item',
                  src['id'],
                ),
              )
              .catchError((Object _) {}),
        );
      }
    }
    await Future.wait(writes);
  }

  /// Replaces the daily `expireIdleItems` scheduled function: when an owner
  /// opens "My items", their idle open/claimed items (30+ days) expire.
  Future<void> _expireOwn(String uid) async {
    try {
      final mine = await _col('items').where('ownerId', isEqualTo: uid).get();
      for (final doc in mine.docs) {
        final i = _data(doc);
        if (i['isDeleted'] == true || !expired(i)) continue;
        final refs = await _pendingRefs(i['id'], uid);
        await db.runTransaction((tx) async {
          final cur = _data(await tx.get(doc.reference));
          if (!expired(cur)) return;
          final pending = await _txPending(tx, refs);
          tx.update(doc.reference, {
            'status': 'expired',
            'pendingCount': 0,
            'updatedAt': _time(),
          });
          for (final c in pending) {
            tx.update(_ref('claims', c['id']), {
              'status': 'rejected',
              'decisionReason': 'Зарын хугацаа дууссан.',
              'updatedAt': _time(),
            });
            _setLock(tx, c, false);
            _notify(
              tx,
              uid,
              c['claimantId'],
              'claim_rejected',
              'Зарын хугацаа дууслаа',
              cur['title'],
              'claim',
              c['id'],
            );
          }
          _notify(
            tx,
            uid,
            uid,
            'expired',
            'Зарын хугацаа дууслаа',
            cur['title'],
            'item',
            cur['id'],
          );
          _audit(tx, uid, 'item.expire', cur['id']);
        });
      }
    } catch (_) {}
  }

  Query<JsonMap> _ranged(Query<JsonMap> q, JsonMap p, String f) {
    final from = p['from'], to = p['to'];
    if (from is String && from.isNotEmpty) {
      q = q.where(
        f,
        isGreaterThanOrEqualTo: Timestamp.fromDate(
          DateTime.parse('${from}T00:00:00+08:00'),
        ),
      );
    }
    if (to is String && to.isNotEmpty) {
      q = q.where(
        f,
        isLessThan: Timestamp.fromDate(
          DateTime.parse('${to}T00:00:00+08:00').add(const Duration(days: 1)),
        ),
      );
    }
    return q;
  }

  Future<int> _count(Query<JsonMap> q) async =>
      (await q.count().get()).count ?? 0;

  Future<JsonMap> stats(BackendActor? a) async {
    _admin(a);
    final r = <String, dynamic>{};
    for (final c in ['items', 'privateProfiles', 'claims', 'disputes']) {
      r[c] = await _count(
        c == 'items' ? _col(c).where('isDeleted', isEqualTo: false) : _col(c),
      );
    }
    for (final s in ['open', 'claimed', 'verified', 'returned', 'expired']) {
      r[s] = await _count(
        _col('items')
            .where('status', isEqualTo: s)
            .where('isHidden', isEqualTo: false),
      );
    }
    r['openDisputes'] = await _count(
      _col('disputes').where('status', isEqualTo: 'open'),
    );
    return r;
  }

  Future<JsonMap> users(BackendActor? a, JsonMap p) async {
    _admin(a);
    final all = await _col('privateProfiles')
        .orderBy('createdAt', descending: true)
        .get();
    final query = _text(p['query'] ?? '', 'Хайлт', 0, 160).toLowerCase();
    final role = p['role'];
    var rows = all.docs
        .map(_data)
        .where(
          (u) =>
              (role == null || role == '' || (u['role'] ?? 'user') == role) &&
              '${u['name']} ${u['email']} ${u['phone']} ${u['id']}'
                  .toLowerCase()
                  .contains(query),
        )
        .toList();
    final cursor = p['cursor'];
    if (cursor is String && cursor.isNotEmpty) {
      final at = rows.indexWhere((u) => u['id'] == cursor) + 1;
      rows = rows.sublist(at < 0 ? 0 : at);
    }
    final page = rows.take(30).toList();
    await Future.wait(
      page.map((u) async {
        u['itemCount'] = await _count(
          _col('items')
              .where('ownerId', isEqualTo: u['id'])
              .where('isDeleted', isEqualTo: false),
        );
        u['claimCount'] = await _count(
          _col('claims').where('claimantId', isEqualTo: u['id']),
        );
      }),
    );
    return {'rows': page, 'cursor': rows.length > 30 ? page.last['id'] : null};
  }

  Future<JsonMap> auditList(BackendActor? a, JsonMap p) async {
    _admin(a);
    _range(p);
    final logs = await _ranged(
      _col('auditLogs'),
      p,
      'createdAt',
    ).orderBy('createdAt', descending: true).get();
    final profiles = await _col('privateProfiles').get();
    final names = {for (final d in profiles.docs) d.id: d.data()['name']};
    final query = _text(p['query'] ?? '', 'Хайлт', 0, 160).toLowerCase();
    final action = p['action'];
    var rows = logs.docs
        .map(_data)
        .map((v) => {...v, 'actorName': names[v['actorId']] ?? v['actorId']})
        .where(
          (v) =>
              (action == null || action == '' || v['action'] == action) &&
              '${v['actorName']} ${v['actorId']} ${v['action']} ${v['targetId']}'
                  .toLowerCase()
                  .contains(query),
        )
        .toList();
    final cursor = p['cursor'];
    if (cursor is String && cursor.isNotEmpty) {
      final at = rows.indexWhere((r) => r['id'] == cursor) + 1;
      rows = rows.sublist(at < 0 ? 0 : at);
    }
    return {
      'rows': rows.take(30).toList(),
      'cursor': rows.length > 30 ? rows[29]['id'] : null,
    };
  }

  String _month(Object? v) => DateTime.fromMillisecondsSinceEpoch(
    _millis(v) + 8 * 3600000,
    isUtc: true,
  ).toIso8601String().substring(0, 7);

  Future<JsonMap> reports(BackendActor? a, JsonMap p) async {
    _admin(a);
    _range(p);
    final results = await Future.wait([
      _ranged(
        _col('items').where('status', isEqualTo: 'returned'),
        p,
        'returnedAt',
      ).get(),
      _ranged(_col('items'), p, 'eventDate').get(),
      _ranged(_col('claims'), p, 'createdAt').get(),
      _ranged(_col('disputes'), p, 'createdAt').get(),
    ]);
    final returnedDocs = results[0].docs,
        items = results[1].docs,
        claims = results[2].docs,
        disputes = results[3].docs;
    void add(Map<String, dynamic> o, String k) => o[k] = (o[k] ?? 0) + 1;
    final summary = <String, dynamic>{
      'Нийт буцаан олголт': returnedDocs.length,
    };
    final categoriesOut = <String, dynamic>{},
        itemStates = <String, dynamic>{},
        claimStates = <String, dynamic>{},
        trend = <String, dynamic>{};
    for (final d in returnedDocs) {
      add(summary, _month(d.data()['returnedAt']));
    }
    for (final d in items) {
      final i = d.data();
      if (i['isDeleted'] == true) continue;
      add(categoriesOut, '${i['category']}');
      add(itemStates, i['isHidden'] == true ? 'hidden' : '${i['status']}');
      add(trend, '${_month(i['eventDate'])} · ${i['type']}');
    }
    for (final c in claims) {
      add(claimStates, '${c.data()['status']}');
    }
    var rows = returnedDocs.map(_data).toList()
      ..sort((x, y) => _millis(y['returnedAt']) - _millis(x['returnedAt']));
    final cursor = p['cursor'];
    if (cursor is String && cursor.isNotEmpty) {
      final at = rows.indexWhere((r) => r['id'] == cursor) + 1;
      rows = rows.sublist(at < 0 ? 0 : at);
    }
    return {
      'rows': rows.take(50).map(_publicItem).toList(),
      'cursor': rows.length > 50 ? rows[49]['id'] : null,
      'summary': summary,
      'insights': {
        'totals': {
          'Зар': items.where((d) => d.data()['isDeleted'] != true).length,
          'Нэхэмжлэл': claims.length,
          'Нээлттэй маргаан': disputes
              .where((d) => d.data()['status'] == 'open')
              .length,
        },
        'categories': categoriesOut,
        'itemStates': itemStates,
        'claimStates': claimStates,
        'trend': trend,
      },
    };
  }

  /// Builds the CSV on the device (no Cloud Storage on Spark).
  Future<JsonMap> exportReport(BackendActor? a, JsonMap p) async {
    _admin(a);
    _range(p);
    final all = p['scope'] == 'items';
    Query<JsonMap> q = _col('items');
    if (!all) q = q.where('status', isEqualTo: 'returned');
    final docs = await _ranged(q, p, all ? 'eventDate' : 'returnedAt').get();
    String iso(Object? v) => v is Timestamp
        ? v.toDate().toUtc().toIso8601String()
        : (v?.toString() ?? '');
    final lead = RegExp(r'^\s*[=+@-]');
    String cell(Object? v) {
      var s = (v ?? '').toString();
      if (lead.hasMatch(s)) s = "'$s";
      return '"${s.replaceAll('"', '""')}"';
    }

    final rows = docs.docs.where((d) => d.data()['isDeleted'] != true).map((d) {
      final i = d.data();
      return all
          ? [
              d.id,
              i['type'],
              i['title'],
              i['category'],
              i['isHidden'] == true ? 'hidden' : i['status'],
              iso(i['eventDate']),
              '${i['district']} ${i['placeName']}',
            ]
          : [i['title'], i['category'], iso(i['returnedAt'])];
    }).toList();
    final csv =
        '﻿${[
          all ? ['ID', 'Төрөл', 'Нэр', 'Ангилал', 'Төлөв', 'Огноо', 'Байршил'] : ['Нэр', 'Ангилал', 'Буцаасан огноо'],
          ...rows,
        ].map((r) => r.map(cell).join(',')).join('\r\n')}';
    return {'csv': csv, 'count': rows.length};
  }

  Future<JsonMap> dispatch(String op, JsonMap p) async {
    final a = await _actor();
    switch (op) {
      case 'createItem':
        return createItem(a, p);
      case 'updateItem':
        return updateItem(a, p);
      case 'deleteItem':
        return deleteItem(a, p);
      case 'getItem':
        return getItem(a, p);
      case 'listItems':
        return listItems(a, p);
      case 'createClaim':
        return createClaim(a, p);
      case 'getClaim':
        return getClaim(a, p);
      case 'decideClaim':
        return decide(a, p);
      case 'withdrawClaim':
        return withdraw(a, p);
      case 'scheduleHandover':
        return handover(a, p);
      case 'markReturned':
        return returned(a, p);
      case 'createDispute':
        return dispute(a, p);
      case 'resolveDispute':
        return resolve(a, p);
      case 'matches':
        return matches(a, p);
      case 'myClaims':
        return _list(a, p, 'claims', 'claimantId');
      case 'incomingClaims':
        return _list(a, p, 'claims', 'ownerId');
      case 'notifications':
        return _list(a, p, 'notifications', 'recipientId');
      case 'adminDisputes':
        return _list(a, p, 'disputes', null);
      case 'adminUsers':
        return users(a, p);
      case 'adminAudit':
        return auditList(a, p);
      case 'adminReports':
        return reports(a, p);
      case 'adminReportExport':
        return exportReport(a, p);
      case 'adminStats':
        return stats(a);
      case 'getDispute':
        {
          _admin(a);
          final d = _data(await _ref('disputes', p['id']).get());
          return {
            'dispute': d,
            ...await getClaim(a, {'id': d['claimId']}),
          };
        }
      case 'updateProfile':
        {
          final uid = _uid(a),
              name = _text(p['name'], 'Нэр', 1, 80),
              phone = _text(p['phone'], 'Утас', 8, 8);
          if (!RegExp(r'^\d{8}$').hasMatch(phone)) {
            _fail('invalid-argument', 'Утас 8 оронтой байна.');
          }
          await _ref(
            'privateProfiles',
            uid,
          ).update({'name': name, 'phone': phone, 'updatedAt': _time()});
          return {'ok': true};
        }
      case 'hideItem':
        {
          _admin(a);
          final reason = _text(p['reason'], 'Үндэслэл', 5, 300);
          final hidden = p['hidden'] != false;
          await db.runTransaction((tx) async {
            final i = _data(await tx.get(_ref('items', p['id'])));
            if (i['isDeleted'] == true) {
              _fail('failed-precondition', 'Устсан зарыг сэргээхгүй.');
            }
            tx.update(_ref('items', i['id']), {
              'isHidden': hidden,
              'updatedAt': _time(),
            });
            _audit(tx, a!.uid, hidden ? 'item.hide' : 'item.unhide', i['id'], {
              'reason': reason,
            });
          });
          return {'ok': true};
        }
      case 'markRead':
        {
          final uid = _uid(a);
          final n = _data(await _ref('notifications', p['id']).get());
          if (n['recipientId'] != uid) {
            _fail('permission-denied', 'Өөрийн мэдэгдлийг уншина.');
          }
          await _ref('notifications', n['id']).update({'isRead': true});
          return {'ok': true};
        }
      case 'markAllRead':
        {
          final uid = _uid(a);
          final all = await _col('notifications')
              .where('recipientId', isEqualTo: uid)
              .where('isRead', isEqualTo: false)
              .get();
          for (var n = 0; n < all.docs.length; n += 400) {
            final b = db.batch();
            for (final d in all.docs.skip(n).take(400)) {
              b.update(d.reference, {'isRead': true});
            }
            await b.commit();
          }
          return {'updated': all.docs.length};
        }
      case 'registerDevice':
      case 'unregisterDevice':
        // Push delivery needs a server (Cloud Functions), which Spark does
        // not offer. In-app notifications still work through Firestore.
        _uid(a);
        return {'ok': true};
      default:
        _fail('invalid-argument', 'Үйлдэл олдсонгүй.');
    }
  }
}
