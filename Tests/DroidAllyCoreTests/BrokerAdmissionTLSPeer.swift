import Foundation
import Darwin
@testable import DroidAllyCore

#if DEBUG
/// Multi-request real TLS peer for broker admission fault/recovery tests. Test
/// credentials and keys live only in an owned temporary directory, then vanish.
final class BrokerAdmissionTLSPeer:@unchecked Sendable {
    let deviceID=UUID().uuidString.lowercased(),trustID=UUID().uuidString.lowercased(),pairingID=UUID()
    let url:URL,serverPin:String
    private let directory:URL,process:Process
    func setCommandStatus(_ status: String) throws { try status.write(to: directory.appendingPathComponent("command-status"), atomically: true, encoding: .utf8) }
    var requestedPaths:[String] { ((try? String(contentsOf:directory.appendingPathComponent("paths.txt"))) ?? "").split(separator:"\n").map(String.init) }
    var stateBodies:[[String:Any]] { ((try? String(contentsOf:directory.appendingPathComponent("states.jsonl"))) ?? "").split(separator:"\n").compactMap {try? JSONSerialization.jsonObject(with:Data($0.utf8)) as? [String:Any]} }
    var commandBodies:[[String:Any]] { ((try? String(contentsOf:directory.appendingPathComponent("commands.jsonl"))) ?? "").split(separator:"\n").compactMap {try? JSONSerialization.jsonObject(with:Data($0.utf8)) as? [String:Any]} }
    var transferReceiptBodies: [[String: Any]] { ((try? String(contentsOf: directory.appendingPathComponent("transfer-receipts.jsonl"))) ?? "").split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } }
    func setTransferReceiptStatus(_ status: String) throws { try status.write(to: directory.appendingPathComponent("transfer-receipt-status"), atomically: true, encoding: .utf8) }
    func setNotificationPolicy(enabled: Bool, packages: [String], assertedTrust: String? = nil) throws {
        var policy: [String: Any] = ["enabled": enabled, "packages": packages]
        if let assertedTrust { policy["trust_id"] = assertedTrust }
        try JSONSerialization.data(withJSONObject: policy).write(to: directory.appendingPathComponent("notification-policy.json"), options: .atomic)
    }
    func corruptNotificationReceipt() throws { try Data().write(to: directory.appendingPathComponent("notification-receipt-mismatch")) }
    func removeNotificationPolicyCapability() throws { try Data().write(to: directory.appendingPathComponent("notification-policy-incompatible")) }
    var blockedRequestSeen:Bool {FileManager.default.fileExists(atPath:directory.appendingPathComponent("blocked").path)}
    func releaseBlocked(){try? Data([1]).write(to:directory.appendingPathComponent("release"))}
    func resetSnapshot(){try? FileManager.default.removeItem(at:directory.appendingPathComponent("snapshot"))}
    func failEventAuthorization() throws { try Data([1]).write(to: directory.appendingPathComponent("events-unauthorized")) }
    func setEventPollCapacityExhausted(_ exhausted: Bool) throws {
        let flag = directory.appendingPathComponent("events-capacity")
        if exhausted { try Data().write(to: flag, options: .atomic) }
        else { try FileManager.default.removeItem(at: flag) }
    }
    var capacityPollCursors: [Int64] {
        ((try? String(contentsOf: directory.appendingPathComponent("events-capacity-cursors"))) ?? "")
            .split(separator: "\n").compactMap { Int64($0) }
    }
    func setCursorOnlyLimit(_ sequence: Int64) throws {
        try String(sequence).write(to: directory.appendingPathComponent("cursor-only-limit"), atomically: true, encoding: .utf8)
    }
    var cursorOnlyPolls: [(after: Int64, nanoseconds: UInt64)] {
        ((try? String(contentsOf: directory.appendingPathComponent("cursor-only-polls"))) ?? "")
            .split(separator: "\n").compactMap { line in
                let fields = line.split(separator: " ")
                guard fields.count == 2, let after = Int64(fields[0]), let time = UInt64(fields[1]) else { return nil }
                return (after, time)
            }
    }
    func setEventPage(epoch: String, reset: Bool) throws {
        let data = try JSONSerialization.data(withJSONObject: ["epoch": epoch, "events": [], "next_sequence": 0, "reset_required": reset])
        try data.write(to: directory.appendingPathComponent("event-page.json"), options: .atomic)
    }
    /// Cursor-aware additive journal fixture. Existing static event-page tests
    /// keep their original behavior. A forced reset is emitted once per page.
    func setCatalogEventPage(epoch: String, reset: Bool = false, events: [[String: Any]], nextSequence: Int64? = nil) throws {
        let next = nextSequence ?? events.compactMap { ($0["sequence"] as? NSNumber)?.int64Value }.max() ?? 0
        let data = try JSONSerialization.data(withJSONObject: ["epoch": epoch, "events": events, "next_sequence": next, "reset_required": reset, "fixture_page_id": UUID().uuidString])
        try data.write(to: directory.appendingPathComponent("catalog-event-page.json"), options: .atomic)
    }
    init(heartbeat:Bool=false,blockedPath:String="",notificationScopeV2:Bool=true,notificationPolicyV1:Bool=true)throws {
        directory=FileManager.default.temporaryDirectory.appendingPathComponent("admission-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        func openssl(_ args:[String])throws{let p=Process();p.executableURL=URL(fileURLWithPath:"/usr/bin/openssl");p.arguments=args;p.standardError=FileHandle.nullDevice;p.standardOutput=FileHandle.nullDevice;try p.run();p.waitUntilExit();guard p.terminationStatus==0 else{throw NSError(domain:"TLS",code:1)}}
        let configuration=directory.appendingPathComponent("cert.cnf")
        try Data("[req]\ndistinguished_name=dn\nx509_extensions=server\nprompt=no\n[dn]\nCN=DroidAlly test\n[server]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:127.0.0.1\n".utf8).write(to:configuration)
        let key=directory.appendingPathComponent("key.pem"),cert=directory.appendingPathComponent("cert.pem"),der=directory.appendingPathComponent("cert.der")
        try openssl(["req","-x509","-newkey","ec","-pkeyopt","ec_paramgen_curve:prime256v1","-pkeyopt","ec_param_enc:named_curve","-sha256","-nodes","-keyout",key.path,"-out",cert.path,"-days","1","-config",configuration.path])
        try openssl(["x509","-in",cert.path,"-outform","DER","-out",der.path]);serverPin=CompanionClient.sha256(try Data(contentsOf:der))
        let source = #"""
        import socket,ssl,pathlib,sys,json,datetime,threading,time,urllib.parse,hashlib
        root=pathlib.Path(sys.argv[1]);device,trust,pair=sys.argv[2:5];heartbeat=sys.argv[5]=='1';blocked=sys.argv[6];notification_scope=sys.argv[7]=='1';notification_policy=sys.argv[8]=='1'
        ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER);ctx.minimum_version=ssl.TLSVersion.TLSv1_2
        ctx.set_ecdh_curve('prime256v1')
        ctx.load_cert_chain(str(root/'cert.pem'),str(root/'key.pem'))
        server=socket.socket();server.bind(('127.0.0.1',0));server.listen(8)
        (root/'port.tmp').write_text(str(server.getsockname()[1]));(root/'port.tmp').replace(root/'port')
        clock_epoch=device;pair_expiry=int(time.monotonic()*1000)+120000
        catalog_lock=threading.Lock();served_catalog_resets=set()
        policy_file=root/'notification-policy.json'
        def policy():
          value=json.loads(policy_file.read_text()) if policy_file.exists() else {'enabled':False,'packages':[]}
          value={'device_id':device,'trust_id':trust,'phone_sharing_enabled':True,'android_access_granted':True,**value}
          value['packages']=sorted(set(value['packages']))
          value['revision']=hashlib.sha256('\n'.join([value['trust_id'],str(value['enabled']).lower(),*value['packages']]).encode()).hexdigest()
          return value
        def catalog_event_page(query):
          with catalog_lock:
            page=json.loads((root/'catalog-event-page.json').read_text())
            after=int(urllib.parse.parse_qs(query).get('after',['0'])[0])
            page_id=page.pop('fixture_page_id')
            reset=page.get('reset_required',False) and page_id not in served_catalog_resets
            if reset:served_catalog_resets.add(page_id)
            page['reset_required']=reset
            if not reset:page['events']=[event for event in page['events'] if event['sequence']>after]
            return page
        def handle(client):
          try:
            client.settimeout(5)
            with ctx.wrap_socket(client,server_side=True) as stream:
              raw=b''
              while len(raw)<278528:
                block=stream.recv(16384)
                if not block:return
                raw+=block
                if b'\r\n\r\n' in raw:
                  heads,body=raw.split(b'\r\n\r\n',1)
                  length=next((int(line.split(b':',1)[1]) for line in heads.split(b'\r\n') if line.lower().startswith(b'content-length:')),0)
                  if len(body)>=length:break
              lines=heads.decode().split('\r\n');method,path,_=lines[0].split(' ')
              parsed=urllib.parse.urlsplit(path);query=parsed.query;path=parsed.path
              headers={line.split(':',1)[0].lower():line.split(':',1)[1] for line in lines[1:] if ':' in line}
              request=headers.get('x-request-id','').strip()
              with (root/'paths.txt').open('a') as record:record.write(path+'\n')
              if path==blocked:
                (root/'blocked').write_text('1');deadline=time.monotonic()+5
                while not (root/'release').exists() and time.monotonic()<deadline:time.sleep(.002)
              if path=='/v1/commands':
                with (root/'commands.jsonl').open('a') as record:record.write(json.dumps(json.loads(body[:length]))+'\n')
              if method=='GET' and path.startswith('/v1/transfers/') and path.endswith('/chunks/0'):
                chunk=b'DroidAlly fixture chunk'
                chunk_header=('HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nX-Chunk-SHA256: '+hashlib.sha256(chunk).hexdigest()+'\r\nContent-Length: '+str(len(chunk))+'\r\nConnection: close\r\n\r\n').encode()
                stream.sendall(chunk_header+chunk)
                return
              status=200
              if path=='/v1/hello':data={'device_id':device,'device_name':'TLS broker fixture','protocol_min':1,'protocol_max':1,'capabilities':['clock_anchor_v1']+(['notification_scope_v2'] if notification_scope else [])+(['notification_policy_v1'] if notification_scope and notification_policy and not (root/'notification-policy-incompatible').exists() else [])+(['state_heartbeat'] if heartbeat else []),'pairing_available':True,'clock_epoch':clock_epoch,'server_uptime_ms':int(time.monotonic()*1000),'server_time':int(time.time())}
              elif path=='/v1/pair':data={'pairing_id':pair,'status':'pending','expires_at':(datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(seconds=120)).isoformat().replace('+00:00','Z'),'comparison_code':'ABCDEF12','clock_epoch':clock_epoch,'expires_uptime_ms':pair_expiry}
              elif path=='/v1/pair/'+pair:data={'pairing_id':pair,'status':'approved','credential':'A'*43,'trust_id':trust,'device_id':device,'capabilities':[]}
              elif path=='/v1/commands':data={'request_id':request,'status':(root/'command-status').read_text().strip() if (root/'command-status').exists() else 'applied','result':{}}
              elif path=='/v1/identity':data={'device_id':device,'trust_id':trust,'protocol':1}
              elif path=='/v1/diagnostics':data={'service_running':True,'sdk':35}
              elif path=='/v1/notification-policy':data=policy()
              elif path=='/v1/catalog':data={'generation':'c'*64,'items':[],'next_cursor':None}
              elif path=='/v1/catalog/changes':data={'generation':'c'*64,'items':[],'deleted':[]}
              elif path=='/v1/events' and (root/'cursor-only-limit').exists():
                after=int(urllib.parse.parse_qs(query).get('after',['0'])[0])
                advance=after<int((root/'cursor-only-limit').read_text())
                if advance:
                  with (root/'cursor-only-polls').open('a') as record:record.write(f'{after} {time.monotonic_ns()}\n')
                data={'epoch':device,'events':[],'next_sequence':after+int(advance),'reset_required':False}
              elif path.startswith('/v1/events') and (root/'catalog-event-page.json').exists():data=catalog_event_page(query)
              elif path.startswith('/v1/events'):data=json.loads((root/'event-page.json').read_text()) if (root/'event-page.json').exists() else {'epoch':device,'events':[],'next_sequence':0,'reset_required':False}
              else:data={'accepted':True}
              error=None
              if path in ('/v1/notification-policy','/v1/diagnostics') and headers.get('authorization','').strip()!=('Bearer '+'A'*43):
                status=401;error={'code':'unauthorized','message':'Verified credential required'}
              if path=='/v1/commands':
                command=json.loads(body[:length]);requested=command.get('payload',{})
                if command.get('kind')=='notification_preferences':
                  if requested.get('expected_revision')!=policy()['revision']:
                    status=409;error={'code':'notification_policy_changed','message':'Policy changed'}
                  elif data['status']=='applied':
                    candidate=root/'notification-policy.tmp'
                    candidate.write_text(json.dumps({'enabled':requested['enabled'],'packages':requested['packages']}));candidate.replace(policy_file)
                    data['result']={'revision':'0'*64 if (root/'notification-receipt-mismatch').exists() else policy()['revision']}
              if method=='POST' and path.startswith('/v1/transfers/') and path.endswith('/receipt'):
                value=json.loads(body[:length]); value['header_request_id']=request
                with (root/'transfer-receipts.jsonl').open('a') as record:record.write(json.dumps(value)+'\n')
                state_file=root/'transfer-receipt-status'
                state=state_file.read_text().strip() if state_file.exists() else 'downloaded'
                if state=='unavailable':
                  status=503;error={'code':'unavailable','message':'Fixture phone is busy','retryable':True}
                else:
                  data={'transfer_id':path.split('/')[3],'next_index':0,'accepted_bytes':value['accepted_bytes'],'status':state,'committed':True}
              if path=='/v1/events' and (root/'events-unauthorized').exists():status=401;error={'code':'unauthorized','message':'QA revoked trust','retryable':False}
              elif path=='/v1/events' and (root/'events-capacity').exists():status=429;error={'code':'poll_capacity','message':'poll_capacity','retryable':False}
              if path=='/v1/state':
                state=json.loads(body[:length]);
                with (root/'states.jsonl').open('a') as f:f.write(json.dumps(state)+'\n')
                if state.get('unchanged') is True and not (root/'snapshot').exists():status=409;error={'code':'snapshot_required','message':'Snapshot required','retryable':True}
                elif state.get('unchanged') is not True:(root/'snapshot').write_text('1')
              envelope={'protocol':1,'request_id':request}
              envelope['error' if error else 'data']=error if error else data
              response=json.dumps(envelope).encode()
              stream.sendall(b'HTTP/1.1 '+str(status).encode()+b' OK\r\nContent-Type: application/json\r\nContent-Length: '+str(len(response)).encode()+b'\r\nConnection: close\r\n\r\n'+response)
              if status==429 and error['code']=='poll_capacity':
                after=urllib.parse.parse_qs(query).get('after',['0'])[0]
                with (root/'events-capacity-cursors').open('a') as record:record.write(after+'\n')
          except (OSError,ValueError,ssl.SSLError):pass
        while True:
          client,_=server.accept();threading.Thread(target=handle,args=(client,),daemon=True).start()
        """#
        let script=directory.appendingPathComponent("peer.py");try Data(source.utf8).write(to:script)
        process=Process();process.executableURL=URL(fileURLWithPath:"/usr/bin/env");process.arguments=["python3",script.path,directory.path,deviceID,trustID,pairingID.uuidString.lowercased(),heartbeat ? "1" : "0",blockedPath,notificationScopeV2 ? "1" : "0",notificationPolicyV1 ? "1" : "0"];process.standardOutput=FileHandle.nullDevice;process.standardError=FileHandle.nullDevice;try process.run()
        let file=directory.appendingPathComponent("port"),deadline=Date().addingTimeInterval(3)
        var ready:UInt16?
        while Date()<deadline {
            if let text=try? String(contentsOf:file),text.utf8.count<=5,text.utf8.allSatisfy({(48...57).contains($0)}),let value=UInt16(text),value>0 {ready=value;break}
            if !process.isRunning {break}
            Thread.sleep(forTimeInterval:0.003)
        }
        guard let port=ready else{let pid=process.processIdentifier;var status:Int32=0;if waitpid(pid,&status,WNOHANG)==0{kill(pid,SIGKILL)};try? FileManager.default.removeItem(at:directory);throw NSError(domain:"TLSPeer",code:2)}
        url=URL(string:"https://127.0.0.1:\(port)")!
    }
    func close(){let pid=process.processIdentifier;var status:Int32=0;if waitpid(pid,&status,WNOHANG)==0{kill(pid,SIGTERM);let end=Date().addingTimeInterval(0.5);while Date()<end,waitpid(pid,&status,WNOHANG)==0{Thread.sleep(forTimeInterval:0.005)};if waitpid(pid,&status,WNOHANG)==0{kill(pid,SIGKILL)}};try? FileManager.default.removeItem(at:directory)}
}
#endif
