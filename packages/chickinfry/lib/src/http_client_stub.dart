import 'package:http/http.dart' as http;

const isNative = false;
const isSupported = false;
bool knownOffline() => false;
bool isConnectionLoss(Object error) => false;

http.Client createClient(Duration timeout) => http.Client();
