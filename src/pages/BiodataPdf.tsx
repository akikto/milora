import { useState } from 'react';
import { Capacitor } from '@capacitor/core';
import { Directory, Filesystem } from '@capacitor/filesystem';
import { Share } from '@capacitor/share';
import { supabase } from '../lib/supabase';

// A4 at 150 dpi. Each page is drawn on a canvas, so any script (Bengali, Hindi) prints correctly.
const W = 1240;
const H = 1754;
const MARGIN = 100;
const BRAND = '#7a0e44';

type Card = Record<string, string | number | boolean | string[] | null>;

const words = (value: string) => value.replace(/_/g, ' ');

function bytesToBase64(bytes: Uint8Array): string {
  let binary = '';
  for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(binary);
}

// Builds a PDF with one full-page JPEG image per page.
function buildPdf(pages: Uint8Array[]): Uint8Array {
  const enc = new TextEncoder();
  const parts: Uint8Array[] = [];
  const offsets: number[] = [];
  let length = 0;
  const push = (chunk: Uint8Array | string) => {
    const data = typeof chunk === 'string' ? enc.encode(chunk) : chunk;
    parts.push(data);
    length += data.length;
  };
  const object = (id: number, body: (string | Uint8Array)[]) => {
    offsets[id] = length;
    push(`${id} 0 obj\n`);
    body.forEach(push);
    push('\nendobj\n');
  };
  // Points: A4 is 595 x 842.
  const pageIds = pages.map((_, i) => 3 + i * 3);
  push('%PDF-1.4\n');
  object(1, ['<< /Type /Catalog /Pages 2 0 R >>']);
  object(2, [`<< /Type /Pages /Count ${pages.length} /Kids [${pageIds.map((id) => `${id} 0 R`).join(' ')}] >>`]);
  pages.forEach((jpeg, i) => {
    const pageId = pageIds[i];
    const imageId = pageId + 1;
    const contentId = pageId + 2;
    const draw = 'q 595 0 0 842 0 0 cm /Im0 Do Q';
    object(pageId, [`<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /XObject << /Im0 ${imageId} 0 R >> >> /Contents ${contentId} 0 R >>`]);
    object(imageId, [`<< /Type /XObject /Subtype /Image /Width ${W} /Height ${H} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length ${jpeg.length} >>\nstream\n`, jpeg, '\nendstream']);
    object(contentId, [`<< /Length ${draw.length} >>\nstream\n${draw}\nendstream`]);
  });
  const count = 3 + pages.length * 3;
  const xref = length;
  push(`xref\n0 ${count}\n0000000000 65535 f \n`);
  for (let id = 1; id < count; id += 1) push(`${String(offsets[id]).padStart(10, '0')} 00000 n \n`);
  push(`trailer\n<< /Size ${count} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF`);
  const out = new Uint8Array(length);
  let at = 0;
  for (const p of parts) { out.set(p, at); at += p.length; }
  return out;
}

async function loadImage(url: string): Promise<HTMLImageElement | null> {
  return new Promise((resolve) => {
    const img = new Image();
    img.crossOrigin = 'anonymous';
    img.onload = () => resolve(img);
    img.onerror = () => resolve(null);
    img.src = url;
  });
}

async function drawPages(card: Card, photo: HTMLImageElement | null, adminPhone: string | null): Promise<Uint8Array[]> {
  const canvases: HTMLCanvasElement[] = [];
  let ctx!: CanvasRenderingContext2D;
  let y = 0;
  const code = String(card.public_code);
  const stamp = new Date().toLocaleDateString('en-IN', { dateStyle: 'medium' });
  const font = (size: number, weight = 400) => `${weight} ${size}px "Plus Jakarta Sans", "Noto Sans Bengali", system-ui, sans-serif`;

  const newPage = () => {
    const canvas = document.createElement('canvas');
    canvas.width = W;
    canvas.height = H;
    const next = canvas.getContext('2d');
    if (!next) throw new Error('Could not create the PDF on this phone.');
    ctx = next;
    ctx.fillStyle = '#ffffff';
    ctx.fillRect(0, 0, W, H);
    // Faint diagonal watermark so a copied page still shows where it came from.
    ctx.save();
    ctx.translate(W / 2, H / 2);
    ctx.rotate(-Math.PI / 5);
    ctx.fillStyle = 'rgba(122, 14, 68, 0.045)';
    ctx.font = font(64, 700);
    ctx.textAlign = 'center';
    for (let row = -4; row <= 4; row += 1) ctx.fillText(`MiLora · ${code} · ${stamp}`, 0, row * 260);
    ctx.restore();
    ctx.fillStyle = BRAND;
    ctx.fillRect(0, 0, W, 150);
    ctx.fillStyle = '#ffffff';
    ctx.font = font(56, 800);
    ctx.fillText('MiLora Biodata', MARGIN, 98);
    ctx.font = font(34, 600);
    ctx.textAlign = 'right';
    ctx.fillText(code, W - MARGIN, 96);
    ctx.textAlign = 'left';
    canvases.push(canvas);
    y = 220;
  };

  const ensure = (needed: number) => { if (y + needed > H - 160) newPage(); };

  const wrap = (text: string, maxWidth: number): string[] => {
    const lines: string[] = [];
    for (const paragraph of text.split(/\n+/)) {
      let line = '';
      for (const word of paragraph.split(/\s+/)) {
        const test = line ? `${line} ${word}` : word;
        if (ctx.measureText(test).width > maxWidth && line) { lines.push(line); line = word; } else line = test;
      }
      if (line) lines.push(line);
    }
    return lines;
  };

  newPage();
  const textLeft = photo ? MARGIN + 360 : MARGIN;
  if (photo) {
    const boxW = 320;
    const boxH = 420;
    const scale = Math.max(boxW / photo.width, boxH / photo.height);
    const sw = boxW / scale;
    const sh = boxH / scale;
    ctx.drawImage(photo, (photo.width - sw) / 2, (photo.height - sh) / 2, sw, sh, MARGIN, y, boxW, boxH);
  }
  ctx.fillStyle = '#2b111e';
  ctx.font = font(52, 800);
  ctx.fillText(String(card.display_name ?? ''), textLeft, y + 50);
  ctx.font = font(32);
  ctx.fillStyle = '#6c5360';
  const place = [card.locality_public, card.city_town, card.district, card.state].filter(Boolean).join(', ');
  const intro = [`${card.age_years} years`, card.height_cm ? `${card.height_cm} cm` : null, card.kyc_verified ? 'ID verified' : null]
    .filter(Boolean).join(' · ');
  ctx.fillText(intro, textLeft, y + 110);
  let introY = y + 160;
  for (const line of wrap(place, W - MARGIN - textLeft)) { ctx.fillText(line, textLeft, introY); introY += 44; }
  y = Math.max(y + (photo ? 500 : 0), introY + 20);

  const sections: [string, [string, unknown][]][] = [
    ['Personal', [['Marital status', card.marital_status ? words(String(card.marital_status)) : null], ['Mother tongue', card.mother_tongue],
      ['Languages', Array.isArray(card.spoken_languages) ? card.spoken_languages.join(', ') : null], ['Food', card.food_preference],
      ['Community', card.community_public], ['Astrology', card.astro_public]]],
    ['Education and work', [['Education', card.highest_qualification], ['Institution', card.institution], ['Occupation', card.occupation],
      ['Employment', card.employment_type], ['Job location', card.job_location]]],
    ['Family', [['Family type', card.family_type], ['Siblings', card.siblings_summary]]],
    ['About', [['About me', card.about_me], ['Hobbies', card.hobbies], ['Future plans', card.future_plans],
      ['Marriage timeline', card.marriage_timeline], ['Looking for', card.expectations]]],
  ];

  for (const [title, rows] of sections) {
    const filled = rows.filter(([, v]) => v !== null && v !== undefined && String(v).trim() !== '');
    if (!filled.length) continue;
    ensure(140);
    ctx.fillStyle = BRAND;
    ctx.font = font(36, 800);
    ctx.fillText(title, MARGIN, y);
    ctx.fillRect(MARGIN, y + 16, W - MARGIN * 2, 3);
    y += 70;
    for (const [label, value] of filled) {
      ctx.font = font(30);
      const lines = wrap(String(value), W - MARGIN * 2 - 330);
      ensure(lines.length * 42 + 20);
      ctx.fillStyle = '#6c5360';
      ctx.fillText(label, MARGIN, y);
      ctx.fillStyle = '#2b111e';
      lines.forEach((line, i) => ctx.fillText(line, MARGIN + 330, y + i * 42));
      y += lines.length * 42 + 18;
    }
    y += 30;
  }

  // Footer on every page: contact goes only through Admin.
  const footer = `Contact only through MiLora Admin${adminPhone ? ` (${adminPhone})` : ''}. Quote ${code}.`;
  canvases.forEach((canvas, i) => {
    const c = canvas.getContext('2d')!;
    c.fillStyle = '#6c5360';
    c.font = font(26);
    c.fillText(footer, MARGIN, H - 100);
    c.fillText(`Made ${stamp} · Page ${i + 1} of ${canvases.length}`, MARGIN, H - 60);
  });

  const pages: Uint8Array[] = [];
  for (const canvas of canvases) {
    const blob = await new Promise<Blob>((resolve, reject) =>
      canvas.toBlob((b) => (b ? resolve(b) : reject(new Error('Could not create the PDF.'))), 'image/jpeg', 0.88));
    pages.push(new Uint8Array(await blob.arrayBuffer()));
  }
  return pages;
}

export default function BiodataPdf({ userId }: { userId: string }) {
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState('');

  async function make() {
    setBusy(true);
    setMessage('');
    try {
      const [cardRes, photoRes, phoneRes] = await Promise.all([
        supabase.from('public_profile_cards').select('*').eq('id', userId).maybeSingle(),
        supabase.from('profile_photos').select('storage_path').eq('profile_id', userId).eq('review_status', 'approved')
          .is('deleted_at', null).order('is_primary', { ascending: false }).limit(1).maybeSingle(),
        supabase.from('app_settings').select('value').eq('key', 'support_phone_display').maybeSingle(),
      ]);
      if (cardRes.error || !cardRes.data) throw new Error(cardRes.error?.message ?? 'Could not load your profile.');
      const card = cardRes.data as Card;
      let photo: HTMLImageElement | null = null;
      if (photoRes.data?.storage_path) {
        const signed = await supabase.storage.from('profile-photos').createSignedUrl(photoRes.data.storage_path, 60);
        if (signed.data?.signedUrl) photo = await loadImage(signed.data.signedUrl);
      }
      if (document.fonts?.ready) await document.fonts.ready;
      const adminPhone = typeof phoneRes.data?.value === 'string' ? phoneRes.data.value : null;
      const pdf = buildPdf(await drawPages(card, photo, adminPhone));
      const fileName = `MiLora-Biodata-${card.public_code}.pdf`;

      if (Capacitor.isNativePlatform()) {
        // The Android app cannot download files, so the PDF is saved to the app cache and handed to the share sheet.
        const saved = await Filesystem.writeFile({ path: fileName, data: bytesToBase64(pdf), directory: Directory.Cache });
        await Share.share({ title: 'My MiLora biodata', files: [saved.uri], dialogTitle: 'Save or share your biodata' });
        setMessage('Choose where to save or send your biodata.');
      } else {
        const url = URL.createObjectURL(new Blob([pdf as BlobPart], { type: 'application/pdf' }));
        const link = document.createElement('a');
        link.href = url;
        link.download = fileName;
        document.body.appendChild(link);
        link.click();
        link.remove();
        window.setTimeout(() => URL.revokeObjectURL(url), 10000);
        setMessage('Biodata PDF downloaded.');
      }
    } catch (error) {
      const text = error instanceof Error ? error.message : 'Could not create the PDF.';
      // Closing the share sheet without choosing an app is not an error.
      setMessage(/cancel/i.test(text) ? '' : text);
    } finally {
      setBusy(false);
    }
  }

  return (
    <section className="card">
      <h3>Biodata PDF</h3>
      <p className="muted">A one-page biodata with your public details and main photo, to share with family. It has no phone number, email or address. Anyone interested contacts MiLora Admin with your code.</p>
      {message && <p className="trust-notice">{message}</p>}
      <button type="button" className="btn-secondary" disabled={busy} onClick={() => void make()}>{busy ? 'Making PDF...' : 'Download biodata PDF'}</button>
    </section>
  );
}
