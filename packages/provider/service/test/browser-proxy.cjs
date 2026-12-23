// The test fixture terminates connections at a loopback origin. Only a
// browser from that origin can use its WebSocket proxy.
const http = require('node:http');
const net = require('node:net');
module.exports = async function backend(dir, filter = () => false) {
  const proxy = http.createServer((req, res) => {
    if (filter(req,res)) return;
    const upstream = http.request({socketPath:dir+'/service.sock',path:req.url,
      method:req.method,headers:req.headers}, response => {
      if (res.destroyed) return response.resume();
      res.writeHead(response.statusCode,response.headers);
      response.pipe(res);
      res.once("close", () => { if (!res.writableFinished) response.resume(); });
    });
    upstream.on('error', () => res.destroy());
    req.pipe(upstream);
  });
  await new Promise(resolve => proxy.listen(0,'127.0.0.1',resolve));
  const origin = 'http://127.0.0.1:' + proxy.address().port;
  const sockets = new Set();
  proxy.on('upgrade',(req,socket,head) => {
    if (req.headers.origin !== origin || req.url !== '/api/v1') return socket.destroy();
    const upstream = net.connect(dir+'/service.sock', () => {
      const headers = {...req.headers,origin:'https://hosting.test'};
      upstream.write('GET /api/v1 HTTP/1.1\r\n' +
        Object.entries(headers).map(([k,v]) => k+': '+v+'\r\n').join('') + '\r\n');
      upstream.write(head);
      socket.pipe(upstream).pipe(socket);
    });
    sockets.add(socket);
    socket.on('error', () => upstream.destroy());
    upstream.on('error', () => socket.destroy());
    upstream.on('close', () => socket.destroy());
    socket.on('close', () => { sockets.delete(socket); upstream.destroy(); });
  });
  return {proxy,origin,disconnect:() => sockets.forEach(socket => socket.destroy())};
};
