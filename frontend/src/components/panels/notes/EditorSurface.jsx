import React, { useState, useEffect, useRef } from 'react';
import { WarningOutlined, ExclamationCircleOutlined } from '@ant-design/icons';
import VerseSelector from '../../VerseSelector.jsx';
import FmtBtn from './FmtBtn.jsx';
import { TEXT_COLORS, hoverStyleHandlers, noteLimitState } from './noteFormat.js';

const OFF = { bold: false, italic: false, underline: false, highlight: false, color: false };

// Formatting buttons for a contentEditable body. `onMutate` reports the changes
// made straight to the DOM, which fire no input event.
function FormatToolbar({ bodyRef, onMutate }) {
  const [showColors,    setShowColors]    = useState(false);
  const [activeFormats, setActiveFormats] = useState(OFF);
  const colorWrapRef = useRef(null);

  useEffect(() => {
    const qcs = (cmd) => { try { return document.queryCommandState(cmd); } catch { return false; } };

    const onSel = () => {
      if (!bodyRef.current) return;
      const sel = window.getSelection();
      if (!sel || !sel.rangeCount || !bodyRef.current.contains(sel.anchorNode)) {
        setActiveFormats(OFF);
        return;
      }
      let el = sel.anchorNode?.nodeType === Node.TEXT_NODE
        ? sel.anchorNode.parentElement
        : sel.anchorNode;
      let inMark = false;
      let hasColor = false;
      while (el && el !== bodyRef.current) {
        if (el.tagName === 'MARK')                                  inMark    = true;
        if (!hasColor && el.style?.color)                           hasColor  = true;
        if (!hasColor && el.tagName === 'FONT' && el.getAttribute('color')) hasColor = true;
        el = el.parentElement;
      }
      setActiveFormats({
        bold:      qcs('bold'),
        italic:    qcs('italic'),
        underline: qcs('underline'),
        highlight: inMark,
        color:     hasColor,
      });
    };

    document.addEventListener('selectionchange', onSel);
    return () => document.removeEventListener('selectionchange', onSel);
  }, [bodyRef]);

  useEffect(() => {
    if (!showColors) return;
    const close = (e) => { if (!colorWrapRef.current?.contains(e.target)) setShowColors(false); };
    document.addEventListener('mousedown', close);
    return () => document.removeEventListener('mousedown', close);
  }, [showColors]);

  const fmt = (cmd, val = null) => (e) => {
    e.preventDefault();
    bodyRef.current?.focus();
    document.execCommand(cmd, false, val);
  };

  const toggleHighlight = (e) => {
    e.preventDefault();
    bodyRef.current?.focus();
    const sel = window.getSelection();
    if (!sel || !sel.rangeCount) return;

    let node = sel.anchorNode;
    let el   = node?.nodeType === Node.TEXT_NODE ? node.parentElement : node;
    let markEl = null;
    while (el && el !== bodyRef.current) {
      if (el.tagName === 'MARK') { markEl = el; break; }
      el = el.parentElement;
    }

    if (markEl) {
      const parent = markEl.parentNode;
      while (markEl.firstChild) parent.insertBefore(markEl.firstChild, markEl);
      parent.removeChild(markEl);
    } else {
      if (sel.isCollapsed) return;
      const range = sel.getRangeAt(0);
      const mark  = document.createElement('mark');
      try {
        range.surroundContents(mark);
      } catch {
        mark.appendChild(range.extractContents());
        range.insertNode(mark);
      }
      sel.removeAllRanges();
    }
    onMutate();
  };

  const applyColor = (color) => (e) => {
    e.preventDefault();
    setShowColors(false);
    bodyRef.current?.focus();
    document.execCommand('foreColor', false, color);
  };

  const onColorBtnMouseDown = (e) => {
    e.preventDefault();
    bodyRef.current?.focus();
    const sel = window.getSelection();
    if (sel && sel.rangeCount) {
      let node = sel.anchorNode;
      let el   = node?.nodeType === Node.TEXT_NODE ? node.parentElement : node;
      while (el && el !== bodyRef.current) {
        if (el.style?.color) {
          el.style.removeProperty('color');
          if (!el.getAttribute('style')) el.removeAttribute('style');
          setShowColors(false);
          onMutate();
          return;
        }
        if (el.tagName === 'FONT' && el.getAttribute('color')) {
          el.removeAttribute('color');
          setShowColors(false);
          onMutate();
          return;
        }
        el = el.parentElement;
      }
    }
    setShowColors(v => !v);
  };

  const colorSwatchHover = hoverStyleHandlers(
    { transform: 'scale(1.3)', boxShadow: '0 0 0 2px rgba(255,255,255,0.15)' },
    { transform: 'scale(1)', boxShadow: 'none' }
  );

  return (
    <div style={{ display: 'flex', alignItems: 'center', gap: '0.45rem', padding: '0.55rem 0.85rem 0.5rem', flexWrap: 'wrap', borderBottom: '1px solid rgba(255,255,255,0.072)' }}>
      <FmtBtn title="Bold (click again to remove)" onMouseDown={fmt('bold')} active={activeFormats.bold}>
        <strong style={{ fontFamily: 'inherit', fontSize: '1rem', letterSpacing: '0.01em' }}>B</strong>
      </FmtBtn>
      <FmtBtn title="Italic (click again to remove)" onMouseDown={fmt('italic')} active={activeFormats.italic}>
        <em style={{ fontFamily: 'inherit', fontSize: '1rem' }}>I</em>
      </FmtBtn>
      <FmtBtn title="Underline (click again to remove)" onMouseDown={fmt('underline')} active={activeFormats.underline}>
        <span style={{ textDecoration: 'underline', textUnderlineOffset: 3, fontFamily: 'inherit', fontSize: '1rem' }}>U</span>
      </FmtBtn>
      <FmtBtn title="Highlight (click again to remove)" onMouseDown={toggleHighlight} active={activeFormats.highlight}>
        <span style={{ background: activeFormats.highlight ? 'rgba(255,198,26,0.65)' : 'rgba(255,198,26,0.42)', borderRadius: 3, padding: '1px 5px', fontFamily: 'inherit', fontSize: '0.9rem' }}>H</span>
      </FmtBtn>
      <div ref={colorWrapRef} style={{ position: 'relative' }}>
        <FmtBtn title={activeFormats.color ? 'Remove color' : 'Text color'} onMouseDown={onColorBtnMouseDown} active={activeFormats.color}>
          <span style={{ borderBottom: '2.5px solid var(--gold)', paddingBottom: 2, fontFamily: 'inherit', fontSize: '1rem' }}>A</span>
        </FmtBtn>
        {showColors && (
          <div style={{
            position: 'absolute', top: 'calc(100% + 8px)', left: 0,
            display: 'flex', gap: '0.38rem',
            background: 'rgba(12,7,1,0.97)',
            border: 'none',
            borderRadius: 14,
            padding: '0.5rem 0.6rem',
            zIndex: 30,
          }}>
            {TEXT_COLORS.map(color => (
              <button
                key={color}
                onMouseDown={applyColor(color)}
                title={color}
                style={{
                  width: 24, height: 24,
                  borderRadius: '50%',
                  background: color,
                  border: 'none',
                  cursor: 'pointer',
                  padding: 0,
                  flexShrink: 0,
                  transition: 'transform 0.12s, box-shadow 0.12s',
                }}
                {...colorSwatchHover}
              />
            ))}
          </div>
        )}
      </div>
    </div>
  );
}

// The part every note editor shares: verse bar, toolbar, title, body, counter.
export default function EditorSurface({
  header, banners = null, verses, onAddVerse, onRemoveVerse, books, chapterCount, verseCount,
  title, onTitleChange, titleRef, titleProps, bodyRef, onBodyInput, bodyProps, readOnly = false,
  charCount, wordCount, charLimit = null, overText = null, announce = '',
}) {
  const limitState = noteLimitState(charCount, charLimit);

  useEffect(() => {
    if (titleRef.current) {
      titleRef.current.style.height = 'auto';
      titleRef.current.style.height = titleRef.current.scrollHeight + 'px';
    }
  }, [title, titleRef]);

  return (
    <div className="note-editor">
      {header}
      {banners}

      <div className="note-editor-verse-bar">
        {verses.map((v, i) => (
          <span key={`${v.book}|${v.chapter}|${v.verse}|${i}`} className="note-verse-tag">
            <em>{v.book} {v.chapter}:{v.verse}</em>
            {!readOnly && <button className="note-verse-remove" onClick={() => onRemoveVerse(i)}>×</button>}
          </span>
        ))}
        {!readOnly && books?.length > 0 && (
          <VerseSelector books={books} chapterCount={chapterCount} verseCount={verseCount} onSelect={onAddVerse} />
        )}
      </div>

      {!readOnly && <FormatToolbar bodyRef={bodyRef} onMutate={onBodyInput} />}

      <div className="note-editor-body">
        <textarea
          ref={titleRef}
          className="note-title-input"
          placeholder="Title"
          value={title}
          readOnly={readOnly}
          onChange={onTitleChange}
          {...titleProps}
        />
        <div
          ref={bodyRef}
          contentEditable={!readOnly}
          suppressContentEditableWarning
          className="note-body-textarea"
          data-placeholder="Start writing…"
          onInput={onBodyInput}
          {...bodyProps}
        />
      </div>

      {charLimit != null && (
        <div
          className={`note-char-counter note-char-counter--${limitState}`}
          style={{
            padding: '0.4rem 0.85rem', display: 'flex', flexWrap: 'wrap', alignItems: 'center', gap: '0.5rem',
            borderTop: '1px solid rgba(255,255,255,0.072)', fontFamily: 'inherit', fontSize: '0.72rem',
            color: limitState === 'over' ? '#ff9c8f' : limitState === 'warn' ? 'var(--gold)' : 'rgba(242,242,242,0.55)',
          }}
        >
          {limitState === 'warn' && <WarningOutlined aria-hidden="true" />}
          {limitState === 'over' && <ExclamationCircleOutlined aria-hidden="true" />}
          <span>
            {charCount.toLocaleString()} / {charLimit.toLocaleString()} characters
            {' '}(~{wordCount.toLocaleString()} words)
          </span>
          {limitState === 'warn' && <span>Approaching the limit.</span>}
          {limitState === 'over' && (
            <span>
              {(charCount - charLimit).toLocaleString()} characters over.{' '}
              {overText}
            </span>
          )}
        </div>
      )}
      <div role="status" aria-live="polite" className="note-sr-only">
        {announce}
      </div>
    </div>
  );
}
