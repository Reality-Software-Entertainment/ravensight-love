local Reports=require('ravensight.reports')
local json=require('ravensight.json')
local png='\137PNG\r\n\26\n'..'\0\0\0\13IHDR'..'\0\0\0\1\0\0\0\1'..string.rep('\0',9)
local Hmac=require('ravensight.hmac')
-- Lower-case hex SHA-256 without LÖVE, the shape the game's hash function returns.
local function sha256hex(bytes) return (Hmac.sha256(bytes):gsub('.',function(c)return string.format('%02x',c:byte())end)) end
local function readVectors()
 local f=assert(io.open('spec/upload-host-vectors.json','rb'));local text=f:read('*a');f:close();return json.decode(text)
end
local function fixture(hosts,hash)
 local requests={};local core={apiUrl='https://api.ravensight.io',sessionToken='session-fixture',deviceId='player',time=function()return 100000 end,randomHex=function()return string.rep('a',32)end,enabled=true}
 function core:isTrackingEnabled()return self.enabled end
 core.send=function(req,cb)requests[#requests+1]={req=req,cb=cb}end
 local reports=Reports.new(core,hash or function(bytes)if bytes==png then return string.rep('a',64) end return sha256hex(bytes) end,hosts)
 local input={clientId='fixture-001',message='A bug',consent=true,png=png}
 return reports,core,requests,input
end
return {
 {'explicit consent and bounded PNG required',function()
 local r,c,q,i=fixture();i.consent=false;assert(not r.prepare(i));i.consent=true;i.png='bad';assert(not r.prepare(i));i.png=png..string.rep('a',1000000);assert(not r.prepare(i));assert(#q==0)
 end},
 {'full upload uses session only for API and preserves binary PNG',function()
 local r,c,q,i=fixture();local handle=assert(r.prepare(i));local output,err
 assert(r.submit(handle,function(value,e)output=value;err=e end));assert(not r.submit(handle,function()end))
 assert(q[1].req.headers['X-Session-Token']=='session-fixture');assert(json.decode(q[1].req.body).sha256==string.rep('a',64))
 q[1].cb(201,json.encode({id=string.rep('b',24),status='pending'}));q[2].cb(200,json.encode({url='https://files.ravensight.io/',fields={key='fixture',Policy='signed'}}))
 assert(not q[3].req.headers['X-Session-Token']);assert(q[3].req.body:find(png,1,true));assert(q[3].req.body:find('name="file"',1,true)>q[3].req.body:find('name="key"',1,true))
 q[3].cb(204,'');q[4].cb(202,json.encode({id=string.rep('b',24),status='processing'}));assert(output.status=='processing' and not err)
 assert(r.submit(handle,function(value)output=value end));assert(q[5].req.method=='GET');q[5].cb(200,json.encode({id=string.rep('b',24),status='complete'}));assert(output.status=='complete')
 end},
 {'same session retry after ambiguous upload never creates another report',function()
 local r,c,q,i=fixture();local h=assert(r.prepare(i));local err;r.submit(h,function(_,e)err=e end);q[1].cb(201,json.encode({id=string.rep('b',24),status='pending'}));q[2].cb(200,json.encode({url='https://files.ravensight.io',fields={key='x'}}));q[3].cb(0,'');assert(err=='upload_failed');r.submit(h,function()end);assert(q[4].req.method=='GET');c.sessionToken='changed';q[4].cb(200,'{}');assert(not r.submit(h,function()end))
 end},
 {'revocation stops workflow and hostile upload grants fail closed',function()
 local r,c,q,i=fixture();local h=assert(r.prepare(i));local err;r.submit(h,function(_,e)err=e end);c.enabled=false;q[1].cb(201,json.encode({id=string.rep('b',24),status='pending'}));assert(err=='report_session_unavailable' and #q==1)
 for _,url in ipairs({'http://example.com','https://localhost','https://files.ravensight.io@evil.test/'})do
 r,c,q,i=fixture();h=assert(r.prepare(i));r.submit(h,function(_,e)err=e end);q[1].cb(201,json.encode({id=string.rep('b',24),status='pending'}));q[2].cb(200,json.encode({url=url,fields={key='x'}}));assert(err=='invalid_upload' and #q==2)
 end
 end},

 -- The upload host check, version 1 (spec/upload-host-vectors.json, a byte
 -- identical copy of the platform's shared cases). Only Ravensight's own file
 -- host, or a storage host the API signs for today (listed by digest), passes.
 {'upload host check: every shared vector, with the file\'s lists',function()
 local file=readVectors();assert(file.version==1 and #file.cases>40)
 for _,case in ipairs(file.cases)do
 local host=Reports.uploadHost(case.url,sha256hex,file.allowedHosts,{file.testLegacyHostSha256})
 assert((host~=nil)==case.ok,case.name..': expected '..tostring(case.ok))
 end
 assert(sha256hex(file.testLegacyHost)==file.testLegacyHostSha256)
 end},
 {'upload host check: maxLength is accepted on our host, one more is refused',function()
 local file=readVectors();local base='https://files.ravensight.io/'
 local exact=base..string.rep('a',file.maxLength-#base);assert(#exact==file.maxLength)
 assert(Reports.uploadHost(exact,sha256hex)=='files.ravensight.io')
 assert(Reports.uploadHost(exact..'a',sha256hex)==nil)
 end},
 {'upload host check: the built-in lists equal the shared file\'s',function()
 local file=readVectors()
 assert(#Reports.ALLOWED_HOSTS==#file.allowedHosts and #Reports.LEGACY_HOST_SHA256==#file.legacyHostSha256)
 for k,v in ipairs(file.allowedHosts)do assert(Reports.ALLOWED_HOSTS[k]==v,v)end
 for k,v in ipairs(file.legacyHostSha256)do assert(Reports.LEGACY_HOST_SHA256[k]==v,v)end
 -- The defaults are those lists: our host passes, the test legacy host does not.
 assert(Reports.uploadHost('https://files.ravensight.io/reports/',sha256hex)=='files.ravensight.io')
 assert(Reports.uploadHost('https://'..file.testLegacyHost..'/',sha256hex)==nil)
 end},
 {'upload host check: a hash function that fails refuses a host not on the allowed list',function()
 assert(Reports.uploadHost('https://legacy-store.example.net/',function()error('no hash')end,{},{readVectors().testLegacyHostSha256})==nil)
 assert(Reports.uploadHost('https://legacy-store.example.net/',function()return 42 end,{},{readVectors().testLegacyHostSha256})==nil)
 assert(Reports.uploadHost('https://files.ravensight.io/',function()error('no hash')end)=='files.ravensight.io')
 end},
 {'upload address: our host and a legacy host by digest receive the form end to end',function()
 local file=readVectors()
 for _,url in ipairs({'https://files.ravensight.io/','https://files.ravensight.io','https://FILES.Ravensight.IO/reports/','https://files.ravensight.io/reports/?X-Sig=abc%2Fdef','https://Legacy-Store.Example.NET/k?x=1'})do
 local r,c,q,i=fixture({legacyHostSha256={file.testLegacyHostSha256}});local h=assert(r.prepare(i));local output,err
 assert(r.submit(h,function(value,e)output=value;err=e end))
 q[1].cb(201,json.encode({id=string.rep('b',24),status='pending'}));q[2].cb(200,json.encode({url=url,fields={key='fixture',Policy='signed'}}))
 assert(q[3],'no upload sent for '..url);assert(q[3].req.url==url,url)
 assert(not q[3].req.headers['X-Session-Token']);assert(q[3].req.body:find(png,1,true));assert(q[3].req.body:find('name="key"',1,true))
 q[3].cb(204,'');q[4].cb(202,json.encode({id=string.rep('b',24),status='processing'}));assert(output and output.status=='processing' and not err,url)
 end
 end},
 {'upload address: a refused grant sends nothing and fails with invalid_upload',function()
 local refused={'https://upload.example.com/','https://a.files.ravensight.io/','https://files.ravensight.io.example.com/','https://files.ravensight.io./','https://files.ravensight.io@example.com/','https://files.ravensight.io:443/','https://files.ravensight.io/#x','https://files.ravensight.io/a b','https://files.ravensight.io/\r\nX: y','http://files.ravensight.io/','HTTPS://files.ravensight.io/','https://legacy-store.example.net/','https://localhost/','https://127.0.0.1/','https://[::1]/','https:///',42}
 for _,url in ipairs(refused)do
 local r,c,q,i=fixture();local h=assert(r.prepare(i));local err
 r.submit(h,function(_,e)err=e end)
 q[1].cb(201,json.encode({id=string.rep('b',24),status='pending'}));q[2].cb(200,json.encode({url=url,fields={key='x'}}))
 assert(err=='invalid_upload' and #q==2,'accepted '..tostring(url))
 end
 end},
 {'upload address: a 3xx answer is a failed upload and is not followed',function()
 for _,status in ipairs({301,302,303,307,308})do
 local r,c,q,i=fixture();local h=assert(r.prepare(i));local err
 r.submit(h,function(_,e)err=e end)
 q[1].cb(201,json.encode({id=string.rep('b',24),status='pending'}));q[2].cb(200,json.encode({url='https://files.ravensight.io/',fields={key='x'}}))
 q[3].cb(status,'',{location='https://example.com/'})
 assert(err=='upload_failed' and #q==3,'status '..status)
 end
 end},
 {'upload address: a retry is sent only to the host the API returned for this report',function()
 local r,c,q,i=fixture({allowedHosts={'files.ravensight.io','other.ravensight.test'}});local h=assert(r.prepare(i));local err
 r.submit(h,function(_,e)err=e end);q[1].cb(201,json.encode({id=string.rep('b',24),status='pending'}))
 q[2].cb(200,json.encode({url='https://files.ravensight.io/',fields={key='x'}}));assert(q[3].req.url=='https://files.ravensight.io/');q[3].cb(0,'');assert(err=='upload_failed')
 assert(r.submit(h,function(_,e)err=e end));q[4].cb(200,json.encode({id=string.rep('b',24),status='pending'}))
 q[5].cb(200,json.encode({url='https://other.ravensight.test/',fields={key='x'}}))
 assert(err=='invalid_upload' and #q==5,'a retry went to another allowed host')
 -- The same host again (any case) is the API's own address for this report and passes.
 assert(r.submit(h,function(_,e)err=e end));q[6].cb(200,json.encode({id=string.rep('b',24),status='pending'}))
 q[7].cb(200,json.encode({url='https://FILES.ravensight.io/',fields={key='x'}}))
 assert(q[8] and q[8].req.url=='https://FILES.ravensight.io/','the same host was refused')
 end},
}
