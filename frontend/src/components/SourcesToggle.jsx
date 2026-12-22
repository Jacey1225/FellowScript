import { useId, useState } from 'react';

// "Sources (N)" under a finished Ask AI reply (SQUIDWARD spec, 2026-12-22).
// Collapsed capsule, 40 px; opens an opaque card whose rows are whole-row links
// (new tab). Titles, domains and tags are third-party data: rendered as text
// nodes only, and only http(s) URLs become links. All three tradition tags look
// the same; the word carries the meaning.
const TRADITION = { catholic: 'Catholic', orthodox: 'Orthodox', protestant: 'Protestant' };

function safeHref(url) {
  try {
    const u = new URL(String(url || ''));
    return u.protocol === 'https:' || u.protocol === 'http:' ? u.href : null;
  } catch {
    return null;
  }
}

function cleanDomain(domain, href) {
  let d = String(domain || '');
  if (!d && href) { try { d = new URL(href).hostname; } catch { d = ''; } }
  return d.replace(/^https?:\/\//i, '').replace(/^www\./i, '');
}

export function normalizeSources(raw) {
  if (!Array.isArray(raw)) return [];
  return raw
    .filter(s => s && typeof s === 'object')
    .map(s => {
      const url = safeHref(s.url);
      return {
        n: Number.isFinite(s.n) ? s.n : null,
        title: String(s.title || s.work || s.author || '').slice(0, 200),
        domain: url ? cleanDomain(s.domain, url) : '',
        url,
        tradition: TRADITION[String(s.tradition || '').toLowerCase()] || '',
      };
    })
    .filter(s => s.title);
}

import { LinkIcon, ChevronDown, ExternalIcon } from './askAiIcons.jsx';
import '../styles/askai-ember.css';

// Controlled or uncontrolled: AskAi replies pass `open` / `onOpenChange` so a
// tapped [n] marker can open the list; `highlight` marks row n.
export default function SourcesToggle({ sources, className = '', highlight = null, open: openProp, onOpenChange }) {
  const [openState, setOpenState] = useState(false);
  const open = openProp ?? openState;
  const setOpen = (next) => { if (openProp === undefined) setOpenState(next); onOpenChange?.(next); };
  const id = useId();
  const list = normalizeSources(sources);
  if (list.length === 0) return null;
  return (
    <div className={`ai-sources sources-toggle ${className}`.trim()}>
      <button
        type="button"
        className="ai-sources-btn"
        aria-expanded={open}
        aria-controls={id}
        onClick={() => setOpen(!open)}
      >
        <LinkIcon />{`Sources (${list.length})`}<ChevronDown open={open} />
      </button>
      {open && (
        <ul id={id} className="ai-sources-list">
          {list.map((s, i) => {
            const n = s.n || i + 1;
            const cls = `ai-source-row${highlight != null && n === highlight ? ' ai-source-row--on' : ''}`;
            const inner = (
              <>
                <span aria-hidden="true" className="ai-badge">{n}</span>
                <span className="ai-source-main">
                  <span className="ai-source-title">{s.title}</span>
                  {(s.domain || s.tradition) && (
                    <span className="ai-source-sub">
                      {s.domain && <span className="ai-source-domain">{s.domain}</span>}
                      {s.tradition && <span className="ai-tag">{s.tradition}</span>}
                    </span>
                  )}
                </span>
                {s.url && <ExternalIcon />}
              </>
            );
            return (
              <li key={i} data-source-n={n}>
                {s.url
                  ? <a href={s.url} target="_blank" rel="noopener noreferrer" className={cls}>{inner}</a>
                  : <div className={cls}>{inner}</div>}
              </li>
            );
          })}
        </ul>
      )}
    </div>
  );
}
