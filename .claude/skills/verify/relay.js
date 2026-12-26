// node relay.js <token> [request.json ...]: logs in to the test relay as a front-end would, sends
// each request (with its own ids), and prints what comes back. Exits 1 if the relay closes the connection.
const [token, ...requests] = process.argv.slice(2);
const socket = new WebSocket('ws://127.0.0.1:19440/relay', 'swirc.v1');
const queue = [{ type: 'auth', token, client: { name: 'verify', version: '1' } }, ...requests.map((r) => JSON.parse(r))];
let id = 0;
let done = false;
let timer;

function next() {
  clearTimeout(timer);
  timer = setTimeout(() => {
    console.log('no answer in 10 seconds');
    process.exit(1);
  }, 10000);
  const request = queue.shift();
  if (request) return socket.send(JSON.stringify({ ...request, id: ++id }));
  // Events can trail a response by a few milliseconds.
  setTimeout(() => { done = true; socket.close(); }, 300);
}

socket.onmessage = ({ data }) => {
  console.log(data);
  const message = JSON.parse(data);
  if (message.type === 'hello' || message.re === id) next();
};
socket.onerror = () => console.log('could not connect (is swirc running, with the relay on?)');
socket.onclose = ({ code, reason }) => {
  if (!done) console.log(`closed by swirc: ${code} ${reason}`);
  process.exit(done ? 0 : 1);
};
