import 'package:universal_io/io.dart';
import 'package:material_ui/material_ui.dart';
import '../settings.dart';
import '../translations.i18n.dart';
import '../utils/app_http_proxy.dart';
import '../utils/app_webview_proxy.dart';
import '../utils/soundcloud_relay.dart';
import 'elements.dart';

class PrivateSoundCloudRelayScreen extends StatefulWidget {
  const PrivateSoundCloudRelayScreen({super.key});
  @override
  State<PrivateSoundCloudRelayScreen> createState() => _RelayState();
}
class _RelayState extends State<PrivateSoundCloudRelayScreen> {
  late final _url = TextEditingController(text: settings.privateSoundCloudRelayUrl ?? '');
  late final _token = TextEditingController(text: settings.privateSoundCloudRelayToken ?? '');
  late bool _enabled = settings.privateSoundCloudRelayEnabled;
  bool _busy=false;
  String? _status;
  @override
  void dispose() { _url.dispose(); _token.dispose(); super.dispose(); }

  Future<void> _test() async {
    setState(() { _busy=true; _status=null; });
    final client=HttpClient();
    try {
      final base=SoundCloudRelay.validateEndpoint(_url.text);
      final request=await client.getUrl(base.resolve('health')).timeout(const Duration(seconds:10));
      request.headers.set('Authorization','Bearer ${_token.text.trim()}');
      final response=await request.close().timeout(const Duration(seconds:10));
      await response.drain<void>();
      if(mounted) setState(()=>_status=response.statusCode==200 ? 'Relay connected'.i18n : 'Relay rejected the connection'.i18n);
    } catch (_) {
      if(mounted) setState(()=>_status='Could not connect to relay'.i18n);
    } finally {
      client.close(force:true);
      if(mounted) setState(()=>_busy=false);
    }
  }

  Future<void> _save() async {
    setState(()=>_busy=true);
    try {
      SoundCloudRelay.configure(enabled:_enabled,endpoint:_url.text,token:_token.text);
      settings.privateSoundCloudRelayEnabled=_enabled;
      settings.privateSoundCloudRelayUrl=_url.text.trim();
      settings.privateSoundCloudRelayToken=_token.text.trim();
      AppHttpProxy.configure(settings.proxyAddress,username:settings.proxyUsername,password:settings.proxyPassword);
      await AppWebViewProxy.configure(settings.proxyAddress,username:settings.proxyUsername,password:settings.proxyPassword);
      await settings.save();
      if(mounted) Navigator.of(context).pop();
    } catch (_) {
      if(mounted) setState(()=>_status='Could not apply relay settings'.i18n);
    } finally {
      if(mounted) setState(()=>_busy=false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: FreezerAppBar('Private SoundCloud relay'.i18n),
    body: ListView(padding:const EdgeInsets.all(16),children:[
      SwitchListTile(contentPadding:EdgeInsets.zero,title:Text('Enable relay'.i18n),value:_enabled,
        onChanged:_busy ? null : (v)=>setState(()=>_enabled=v)),
      TextField(controller:_url,enabled:!_busy,autocorrect:false,
        decoration:InputDecoration(labelText:'Relay URL'.i18n)),
      const SizedBox(height:12),
      TextField(controller:_token,enabled:!_busy,obscureText:true,autocorrect:false,enableSuggestions:false,
        decoration:InputDecoration(labelText:'Relay token'.i18n)),
      const SizedBox(height:16),
      if(_status!=null) Text(_status!),
      const SizedBox(height:12),
      OutlinedButton(onPressed:_busy ? null : _test,child:Text('Test connection'.i18n)),
      FilledButton(onPressed:_busy ? null : _save,child:Text('Save'.i18n)),
    ]),
  );
}
