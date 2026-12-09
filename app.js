import * as http from 'http';
import * as path from 'path';
import latex2pdf from 'node-latex';

// Optional directories pdflatex searches for relative paths in \includegraphics, \input etc. (TEXINPUTS),
// e.g. "/assets"; several directories are separated by ":". They are searched before the TeX Live tree, so
// the feature is opt-in: a file in them replaces a package of the same name in every document.
const inputs = (process.env.LATEX_INPUTS || '').split(path.delimiter).filter(Boolean);

http.createServer(function (req, res) {

    // Check method
    if (req.method !== 'POST') {
        res.writeHead(400, { "Content-Type": "text/html" });
        res.end('POST only!');
        return;
    }

    // Get LaTeX
    let latex = '';
    req.on('data', (chunk) => {
        latex += chunk;
    });
    req.on('end', () => {

        // Check body
        if (!latex) {
            res.writeHead(400, { "Content-Type": "text/html" });
            res.end('Missing LaTeX');
            return
        }

        try {
            res.setHeader('Content-Type', 'application/pdf');
            const pdf = latex2pdf(latex, inputs.length ? {passes: 2, inputs} : {passes: 2});
            pdf.pipe(res);
            pdf.on('error', err => {
                res.writeHead(400, { "Content-Type": "text/html" });
                res.end(err.message);
            });
        } catch (e) {
            res.writeHead(500, { "Content-Type": "text/html" });
            res.end(e.message);
        }
    });
}).listen(80);
