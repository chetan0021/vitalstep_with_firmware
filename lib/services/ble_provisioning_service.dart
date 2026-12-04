import 'dart:async';
import 'dart:convert';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:stacked/stacked.dart';

class BleProvisioningService with ListenableServiceMixin {
  // UUIDs from Arduino sketch
  static const String serviceUuid = "6b1a0001-4b4a-4a3f-9f0a-3a2b6c8e1a10";
  static const String wifiScanUuid = "6b1a0002-4b4a-4a3f-9f0a-3a2b6c8e1a10";
  static const String wifiCredsUuid = "6b1a0003-4b4a-4a3f-9f0a-3a2b6c8e1a10";
  static const String wifiStatusUuid = "6b1a0004-4b4a-4a3f-9f0a-3a2b6c8e1a10";
  static const String adminCfgUuid = "6b1a0006-4b4a-4a3f-9f0a-3a2b6c8e1a10";

  BluetoothDevice? _connectedDevice;
  BluetoothCharacteristic? _scanChar;
  BluetoothCharacteristic? _credsChar;
  BluetoothCharacteristic? _statusChar;
  BluetoothCharacteristic? _adminChar;

  StreamSubscription<List<ScanResult>>? _scanSubscription;
  StreamSubscription<List<int>>? _wifiScanSubscription;
  StreamSubscription<List<int>>? _wifiStatusSubscription;
  Timer? _wifiScanTimeoutTimer;

  ReactiveList<ScanResult> discoveredDevices = ReactiveList<ScanResult>();
  ReactiveList<Map<String, dynamic>> scannedNetworks = ReactiveList<Map<String, dynamic>>();

  ReactiveValue<String> connectionStatus = ReactiveValue<String>('Disconnected');
  ReactiveValue<String> wifiProvisionStatus = ReactiveValue<String>('');
  ReactiveValue<String> wifiScanStatus = ReactiveValue<String>('');
  ReactiveValue<bool> isScanningBle = ReactiveValue<bool>(false);
  ReactiveValue<bool> isScanningWifi = ReactiveValue<bool>(false);

  BleProvisioningService() {
    listenToReactiveValues([
      discoveredDevices,
      scannedNetworks,
      connectionStatus,
      wifiProvisionStatus,
      wifiScanStatus,
      isScanningBle,
      isScanningWifi,
    ]);
    FlutterBluePlus.isScanning.listen((scanning) {
      isScanningBle.value = scanning;
    });
  }

  Future<void> startBleScan() async {
    discoveredDevices.clear();
    isScanningBle.value = true;

    // Request BLE & Location permissions (required on Android 11 for BLE scan)
    await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.locationWhenInUse,
    ].request();

    // Ensure Bluetooth is on
    if (await FlutterBluePlus.adapterState.first == BluetoothAdapterState.off) {
      isScanningBle.value = false;
      throw Exception('Bluetooth is off. Please turn on Bluetooth and Location.');
    }

    await _scanSubscription?.cancel();
    _scanSubscription = FlutterBluePlus.onScanResults.listen((results) {
      for (ScanResult r in results) {
        final name = r.device.platformName.isNotEmpty
            ? r.device.platformName
            : r.advertisementData.advName;
        if (name.startsWith("PalmPressure")) {
          if (!discoveredDevices.any((d) => d.device.remoteId == r.device.remoteId)) {
            discoveredDevices.add(r);
          }
        }
      }
    });

    // Note: startScan returns as soon as scanning begins;
    // FlutterBluePlus.isScanning stream sets isScanningBle.value = false after 10s.
    await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));
  }

  Future<void> stopBleScan() async {
    await FlutterBluePlus.stopScan();
    await _scanSubscription?.cancel();
    isScanningBle.value = false;
  }

  Future<void> connectToDevice(BluetoothDevice device) async {
    connectionStatus.value = 'Connecting...';
    try {
      await device.connect(autoConnect: false, timeout: const Duration(seconds: 10), license: License.nonprofit);
      _connectedDevice = device;
      try {
        await device.requestMtu(512);
      } catch (_) {}
      connectionStatus.value = 'Discovering Services...';

      List<BluetoothService> services = await device.discoverServices();
      BluetoothService? targetService;

      for (var service in services) {
        if (service.uuid.toString() == serviceUuid) {
          targetService = service;
          break;
        }
      }

      if (targetService == null) {
        throw Exception("Provisioning service not found on device");
      }

      for (var char in targetService.characteristics) {
        if (char.uuid.toString() == wifiScanUuid) _scanChar = char;
        if (char.uuid.toString() == wifiCredsUuid) _credsChar = char;
        if (char.uuid.toString() == wifiStatusUuid) _statusChar = char;
        if (char.uuid.toString() == adminCfgUuid) _adminChar = char;
      }

      if (_statusChar != null) {
        await _statusChar!.setNotifyValue(true);
        _wifiStatusSubscription = _statusChar!.onValueReceived.listen((value) {
          final status = utf8.decode(value);
          wifiProvisionStatus.value = status;
        });
      }

      if (_scanChar != null) {
        await _scanChar!.setNotifyValue(true);
        _wifiScanSubscription = _scanChar!.onValueReceived.listen((value) {
          final jsonStr = utf8.decode(value);
          if (jsonStr.isEmpty) return;
          try {
            final decoded = jsonDecode(jsonStr);
            if (decoded.containsKey('done') && decoded['done'] == true) {
              _wifiScanTimeoutTimer?.cancel();
              isScanningWifi.value = false;
              if (scannedNetworks.isEmpty) {
                final err = decoded['err'];
                wifiScanStatus.value = err != null
                    ? 'Device Wi-Fi scan failed (code $err). Please flash latest firmware and retry.'
                    : 'Device found 0 nearby 2.4 GHz Wi-Fi networks.';
              }
            } else if (decoded.containsKey('ssid')) {
              final ssid = (decoded['ssid'] ?? '').toString();
              if (ssid.isNotEmpty && !scannedNetworks.any((net) => net['ssid'] == ssid)) {
                scannedNetworks.add(decoded as Map<String, dynamic>);
              }
            }
          } catch (e) {
            print("Error parsing Wi-Fi scan result: $e");
          }
        });
      }

      connectionStatus.value = 'Connected';
    } catch (e) {
      connectionStatus.value = 'Failed to connect: $e';
      rethrow;
    }
  }

  Future<void> requestWifiScan() async {
    if (_scanChar == null) {
      isScanningWifi.value = false;
      wifiScanStatus.value = 'BLE scan characteristic not ready. Reconnect device.';
      throw Exception("Scan characteristic not found");
    }
    scannedNetworks.clear();
    wifiScanStatus.value = '';
    isScanningWifi.value = true;
    _wifiScanTimeoutTimer?.cancel();
    _wifiScanTimeoutTimer = Timer(const Duration(seconds: 15), () {
      if (isScanningWifi.value) {
        isScanningWifi.value = false;
        if (scannedNetworks.isEmpty) {
          wifiScanStatus.value = 'Scan timed out waiting for device response.';
        }
      }
    });

    try {
      if (!_scanChar!.isNotifying) {
        await _scanChar!.setNotifyValue(true);
      }
      await _scanChar!.write(utf8.encode("SCAN"), withoutResponse: false);
    } catch (e) {
      _wifiScanTimeoutTimer?.cancel();
      isScanningWifi.value = false;
      wifiScanStatus.value = 'BLE scan request failed: $e';
      rethrow;
    }
  }

  Future<void> sendWifiCredentials(String ssid, String password) async {
    if (_credsChar == null) throw Exception("Credentials characteristic not found");
    
    final payload = jsonEncode({
      "ssid": ssid,
      "password": password,
    });
    
    await _credsChar!.write(utf8.encode(payload));
  }

  BluetoothDevice? get connectedDevice => _connectedDevice;
  bool get hasAdminCharacteristic => _adminChar != null;

  /// Send OTA Admin Device Identity (Device Code, Secret, optional ID)
  Future<void> sendAdminDeviceConfig({
    required String deviceCode,
    required String deviceSecret,
    String? deviceId,
  }) async {
    if (_adminChar == null) {
      throw Exception("Admin configuration characteristic (6b1a0006) not found on device");
    }

    final Map<String, dynamic> payloadMap = {
      "code": deviceCode.trim(),
      "secret": deviceSecret.trim(),
    };
    if (deviceId != null && deviceId.trim().isNotEmpty) {
      payloadMap["devid"] = deviceId.trim();
    }

    final payload = jsonEncode(payloadMap);
    await _adminChar!.write(utf8.encode(payload), withoutResponse: false);
  }

  Future<void> disconnect() async {
    _wifiScanTimeoutTimer?.cancel();
    await _wifiScanSubscription?.cancel();
    await _wifiStatusSubscription?.cancel();
    isScanningWifi.value = false;
    if (_connectedDevice != null) {
      await _connectedDevice!.disconnect();
      _connectedDevice = null;
    }
    connectionStatus.value = 'Disconnected';
  }
}
