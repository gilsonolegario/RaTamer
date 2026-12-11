import express from 'express';
import path from 'path';
import { fileURLToPath } from 'url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const app = express();
const PORT = parseInt(process.env.PORT || '3000', 10);
const HOST = '0.0.0.0';

// API endpoints
app.get('/api/health', (req, res) => {
  res.json({ status: 'ok', app: 'RaTamer', version: '1.0.7' });
});

app.get('/api/info', (req, res) => {
  res.json({
    name: 'RaTamer',
    version: '1.0.7',
    description: 'RaTamer drives Logitech MX Master mice over HID++ 2.0: per-button remapping, SmartShift, DPI cycling and trackpad-style smooth scrolling.',
    supportedDevices: ['MX Master 3', 'MX Master 2S', 'MX Master 3S', 'MX Anywhere', 'MX Vertical'],
    license: 'MIT'
  });
});

// Serve static files from docs and workspace root
const docsPath = path.join(__dirname, 'docs');
app.use(express.static(docsPath));
app.use('/docs', express.static(docsPath));
app.use(express.static(__dirname));

// Fallback to docs/index.html for SPA/HTML navigation
app.get('*', (req, res) => {
  res.sendFile(path.join(docsPath, 'index.html'));
});

app.listen(PORT, HOST, () => {
  console.log(`[RaTamer] Server listening on http://${HOST}:${PORT}`);
});
