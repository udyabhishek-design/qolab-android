// F1 regression test — cross-user chat cache leak.
//
// Introduced with the Expando-based chat caches (7a6d082 / 6d334d3):
// ChatListController._indexCache and ConversationController
// _detailCache/_msgCache are keyed by the single app-wide QolabApi
// instance. Without clearing on the signedOut transition, user B logging
// in on the same app instance would see user A's cached chat index,
// conversation details, and message bodies until fresh data loads.
//
// Fix: AuthController.logout() and the session-expiry path in restore()
// call ChatListController.clearSessionCaches(api).
//
// These tests simulate the whole flow WITHOUT real login by driving the
// controllers directly (the caches are populated via the same public
// code paths the app uses — ChatListController.refresh() and
// ConversationController.load()) and then performing an authenticated
// logout through AuthController against a mock backend, which exercises
// the real cleanup path (store.clear + cookies + caches).
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:qolab_app/api/qolab_api.dart';
import 'package:qolab_app/auth/auth_controller.dart';
import 'package:qolab_app/auth/session_store.dart';
import 'package:qolab_app/chat/chat_controller.dart';

import 'qolab_api_test.dart' show MockLaravel;

void main() {
  late MockLaravel mock;
  late QolabApi api;
  late AuthController auth;
  late MemorySessionStore store;

  Map<String, dynamic> indexPropsFor(String userName) => {
        'channels': {
          'dm': [
            {
              'id': 56,
              'name': 'DM with $userName',
              'type': 'dm',
              'members_count': 2,
            },
          ],
          'group': [],
          'company': [],
          'department': [],
        },
        'available_users': [],
        'employees': [],
      };

  Map<String, dynamic> detailPropsFor(String userName) => {
        'channel': {
          'id': 56,
          'name': 'DM with $userName',
          'type': 'dm',
        },
        'channels': {},
        'employees': [],
      };

  Map<String, dynamic> messagePageFor(String userName) => {
        'data': [
          {
            'id': 1,
            'channel_id': 56,
            'user_id': 7,
            'body': 'secret body from $userName',
            'created_at': '2026-11-19T10:00:00Z',
          },
        ],
        'meta': {'current_page': 1, 'last_page': 1, 'total': 1},
      };

  Future<void> populateCachesFor(String userName) async {
    mock.chatIndexPropsOverride = indexPropsFor(userName);
    mock.channelDetailPropsOverride = detailPropsFor(userName);
    mock.messagePages = {1: messagePageFor(userName)};

    final list = ChatListController(api: api);
    await list.refresh();
    final convo = ConversationController(
        api: api, channelId: 56, myUserId: 5);
    await convo.load();
    expect(list.index.value!.direct.single.name, 'DM with $userName');
    expect(convo.messages.single.body, 'secret body from $userName');
    list.dispose();
    convo.dispose();
  }

  setUp(() async {
    mock = MockLaravel();
    await mock.start();
    api = QolabApi(origin: mock.origin);
    store = MemorySessionStore();
    auth = AuthController(api: api, store: store);
  });

  tearDown(() async {
    await mock.stop();
  });

  test(
      'F1: user B logging in after user A logs out sees NO cached A data '
      '(same QolabApi instance)', () async {
    // ---- User A session: real login, then populate chat caches.
    await auth.login('user@qolab.test', 'secret123');
    expect(auth.status, AuthStatus.signedIn);
    await populateCachesFor('userA');

    // Caches hold user A's data (the leak precondition).
    final aList = ChatListController(api: api);
    expect(aList.index.state.name, 'loaded',
        reason: 'index should be cached before logout');
    expect(aList.index.value!.direct.single.name, 'DM with userA');
    aList.dispose();

    // ---- User A logs out — cleanup must clear the caches.
    await auth.logout();
    expect(auth.status, AuthStatus.signedOut);

    // ---- User B logs in on the SAME app instance (same QolabApi).
    await auth.login('user@qolab.test', 'secret123');
    expect(auth.status, AuthStatus.signedIn);

    // A fresh ChatListController must NOT seed from user A's index.
    final bList = ChatListController(api: api);
    expect(bList.index.state.name, 'loading',
        reason: 'no cached chat index may survive a logout/login');
    expect(bList.index.hasValue, isFalse);

    // A fresh ConversationController on the same channel id must NOT
    // seed A's detail or message bodies.
    final bConvo = ConversationController(api: api, channelId: 56, myUserId: 5);
    expect(bConvo.detail.hasValue, isFalse,
        reason: 'no cached conversation detail may survive a logout/login');
    expect(bConvo.messages, isEmpty,
        reason: 'no cached message bodies may survive a logout/login');
    expect(bConvo.initialHistoryLoading, isTrue,
        reason: 'history must show loading state until fresh server data');
    bList.dispose();
    bConvo.dispose();

    // And after loading, user B sees their OWN server data.
    mock.chatIndexPropsOverride = indexPropsFor('userB');
    mock.channelDetailPropsOverride = detailPropsFor('userB');
    mock.messagePages = {1: messagePageFor('userB')};
    final bList2 = ChatListController(api: api);
    await bList2.refresh();
    expect(bList2.index.value!.direct.single.name, 'DM with userB');
    bList2.dispose();
  });

  test('F1: session-expiry path (restore → expired) also clears caches',
      () async {
    await auth.login('user@qolab.test', 'secret123');
    await populateCachesFor('userA');

    // Simulate server-side session death: hit /logout directly WITHOUT
    // going through AuthController.logout() (which would clear the caches
    // itself). The mock invalidates the session server-side; the next
    // validate call in restore() sees 302 /login → signedOut, running the
    // expiry cleanup that must clear the shared caches.
    await api.logout();
    final auth2 = AuthController(api: api, store: store);
    await auth2.restore();
    expect(auth2.status, AuthStatus.signedOut,
        reason: 'expired session must land on signedOut');

    final newList = ChatListController(api: api);
    expect(newList.index.state.name, 'loading',
        reason: 'session expiry must clear the chat index cache');
    final newConvo = ConversationController(api: api, channelId: 56, myUserId: 5);
    expect(newConvo.messages, isEmpty,
        reason: 'session expiry must clear cached message bodies');
    newList.dispose();
    newConvo.dispose();
  });

  test('F1: clearSessionCaches is safe to call with empty caches', () async {
    // No login, no data — clearing must not throw and must leave the
    // caches empty (fresh controllers see loading state).
    ChatListController.clearSessionCaches(api);
    final list = ChatListController(api: api);
    expect(list.index.state.name, 'loading');
    list.dispose();
  });
}
