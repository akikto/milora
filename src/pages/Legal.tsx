import { useState } from 'react';

// Opens a policy inside the app (an overlay), so forms in progress are not lost and it works in the Android app.
export default function LegalLink({ section, children }: { section: string; children: string }) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <button type="button" className="btn-link inline-link" onClick={(e) => { e.preventDefault(); setOpen(true); }}>{children}</button>
      {open && (
        <div className="legal-overlay" role="dialog" aria-modal="true" aria-label={children}>
          <div className="legal-box">
            <button type="button" className="btn-secondary" onClick={() => setOpen(false)}>Close</button>
            <iframe title={children} src={`/legal.html#${section}`} />
          </div>
        </div>
      )}
    </>
  );
}
