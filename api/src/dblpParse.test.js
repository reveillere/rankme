import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { streamDblpRecords } from './admin.js';

// Until this test, nothing in CI parsed DBLP XML, so a breaking sax
// upgrade (sax 2 dropped createStream) would have passed green. The
// fixture mirrors what the real dump does that the parser depends on:
// ISO-8859-1 bytes (declared as such), the DOCTYPE, dblp.dtd's HTML-style
// named entities, repeated fields, markup inside <title>, several record
// types, and a record larger than one read chunk.
const latin1Dump = (body) => Buffer.from(
    '<?xml version="1.0" encoding="ISO-8859-1"?>\n'
    + '<!DOCTYPE dblp SYSTEM "dblp.dtd">\n'
    + `<dblp>\n${body}\n</dblp>\n`,
    'latin1',
);

const FIXTURE = `
<article mdate="2024-05-01" key="journals/tcs/Muller24">
<author>J\u00fcrgen M\u00fcller</author>
<author>Jos&eacute; Garc&iacute;a</author>
<author>Fran&ccedil;ois L&eacute;vy</author>
<title>On L<sub>1</sub> bounds &amp; <i>fast</i> graphs.</title>
<journal>Theor. Comput. Sci.</journal>
<year>2024</year>
<ee>https://doi.org/10.1016/x&amp;y</ee>
<url>db/journals/tcs/tcs999.html#Muller24</url>
</article>
<inproceedings mdate="2023-01-10" key="conf/icse/Old23">
<author>Ana \u00c9lise</author>
<title>Old paper.</title>
<booktitle>ICSE</booktitle>
<year>2023</year>
</inproceedings>
<www mdate="2024-06-02" key="homepages/07/1990">
<author>Ren\u00e9 Dupont</author>
<url>https://example.org/~rene</url>
</www>
<phdthesis mdate="2024-07-03" key="phd/Long24">
<author>A. Long</author>
<title>${'x'.repeat(200_000)}</title>
<school>Univ. Bordeaux</school>
<year>2024</year>
</phdthesis>`;

async function parseFixture(keep) {
    const dir = await mkdtemp(path.join(tmpdir(), 'dblp-parse-'));
    const file = path.join(dir, 'dblp.xml');
    await writeFile(file, latin1Dump(FIXTURE));
    const records = [];
    try {
        await streamDblpRecords(file, {
            keep,
            flush: async (nodeType, batch) => {
                for (const doc of batch) records.push({ nodeType, doc });
            },
        });
    } finally {
        await rm(dir, { recursive: true, force: true });
    }
    return records;
}

test('streamDblpRecords decodes an ISO-8859-1 dump into one document per record', async () => {
    const records = await parseFixture();
    assert.deepEqual(records.map((r) => r.nodeType).sort(), ['article', 'inproceedings', 'phdthesis', 'www']);

    const article = records.find((r) => r.nodeType === 'article').doc;
    assert.deepEqual(article, {
        key: 'journals/tcs/Muller24',
        mdate: '2024-05-01',
        _id: 'journals/tcs/Muller24',
        author: ['Jürgen Müller', 'José García', 'François Lévy'],
        // Each text piece is trimmed before it is joined (wireRecordParser),
        // so the spaces around <sub>/<i> go: this pins today's behaviour.
        title: 'On L1bounds &fastgraphs.',
        journal: 'Theor. Comput. Sci.',
        year: '2024',
        ee: 'https://doi.org/10.1016/x&y',
        url: 'db/journals/tcs/tcs999.html#Muller24',
    });

    const www = records.find((r) => r.nodeType === 'www').doc;
    assert.equal(www.author, 'René Dupont');

    const thesis = records.find((r) => r.nodeType === 'phdthesis').doc;
    assert.equal(thesis.title.length, 200_000);
    assert.equal(thesis.school, 'Univ. Bordeaux');
});

test('streamDblpRecords only queues the records keep() accepts', async () => {
    const records = await parseFixture((nodeType, doc) => doc.mdate > '2024-01-01');
    assert.deepEqual(records.map((r) => r.doc.key).sort(), ['homepages/07/1990', 'journals/tcs/Muller24', 'phd/Long24']);
});

test('streamDblpRecords rejects malformed XML instead of hanging', async () => {
    const dir = await mkdtemp(path.join(tmpdir(), 'dblp-parse-'));
    const file = path.join(dir, 'dblp.xml');
    await writeFile(file, latin1Dump('<article mdate="2024-01-01" key="k"><title>oops</article>'));
    try {
        await assert.rejects(streamDblpRecords(file, { flush: async () => {} }));
    } finally {
        await rm(dir, { recursive: true, force: true });
    }
});
