import 'package:flutter_test/flutter_test.dart';

import 'package:luci_mobile/services/mock_api_service.dart';
import 'package:luci_mobile/services/mock_auth_service.dart';
import 'package:luci_mobile/state/app_state.dart';

void main() {
  test(
    'disposed AppState suppresses late notifications and double dispose',
    () {
      final state = AppState.forTesting(
        apiService: MockApiService(),
        authService: MockAuthService(),
      );
      var notifications = 0;
      state.addListener(() => notifications++);
      state.notifyListeners();
      expect(notifications, 1);
      state.dispose();
      // A late async continuation calling notifyListeners after dispose must
      // not throw (ChangeNotifier would otherwise throw on a disposed object).
      expect(() => state.notifyListeners(), returnsNormally);
      expect(notifications, 1);
      // Double dispose must be a no-op rather than throwing.
      expect(state.dispose, returnsNormally);
    },
  );
}
