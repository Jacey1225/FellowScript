// @vitest-environment jsdom
import { describe, it, expect, afterEach } from 'vitest';
import { render, screen, fireEvent, cleanup } from '@testing-library/react';
import SourcesToggle, { normalizeSources } from './SourcesToggle.jsx';

const SOURCES = [
  { n: 1, title: 'What Is Grace?', domain: 'ligonier.org', url: 'https://learn.ligonier.org/articles/what-grace', tradition: 'protestant' },
  { n: 2, title: 'Catholic Encyclopedia: Actual Grace', domain: 'newadvent.org', url: 'https://www.newadvent.org/cathen/06689x.htm', tradition: 'catholic' },
  { n: 3, title: 'John Calvin, Institutes, Book 3', domain: 'www.gutenberg.org', url: '', tradition: '' },
];

afterEach(cleanup);

describe('SourcesToggle', () => {
  it('renders nothing without sources', () => {
    const { container } = render(<SourcesToggle sources={undefined} />);
    expect(container.firstChild).toBeNull();
    const again = render(<SourcesToggle sources={[]} />);
    expect(again.container.firstChild).toBeNull();
  });

  it('is collapsed by default and shows the count', () => {
    render(<SourcesToggle sources={SOURCES} />);
    const btn = screen.getByRole('button', { name: /Sources \(3\)/ });
    expect(btn.getAttribute('aria-expanded')).toBe('false');
    expect(screen.queryByText('What Is Grace?')).toBeNull();
  });

  it('expands to links and collapses again', () => {
    render(<SourcesToggle sources={SOURCES} />);
    const btn = screen.getByRole('button', { name: /Sources/ });
    fireEvent.click(btn);
    expect(btn.getAttribute('aria-expanded')).toBe('true');
    const link = screen.getByRole('link', { name: /What Is Grace\?/ });
    expect(link.getAttribute('href')).toBe('https://learn.ligonier.org/articles/what-grace');
    expect(link.getAttribute('rel')).toContain('noopener');
    expect(screen.getByText('Catholic')).toBeTruthy();
    expect(screen.getByText('newadvent.org')).toBeTruthy();
    // a library source has no link: plain text
    expect(screen.queryByRole('link', { name: /Calvin/ })).toBeNull();
    expect(link.textContent).toContain('ligonier.org');
    expect(screen.getByText('John Calvin, Institutes, Book 3')).toBeTruthy();
    fireEvent.click(btn);
    expect(screen.queryByText('What Is Grace?')).toBeNull();
  });

  it('never makes a link from a non-http url and renders titles as text', () => {
    const list = normalizeSources([
      { n: 1, title: '<img src=x onerror=alert(1)>', url: 'javascript:alert(1)' },
      { n: 2, title: 'ok', url: 'data:text/html,hi' },
    ]);
    expect(list.map(s => s.url)).toEqual([null, null]);
    render(<SourcesToggle sources={list} />);
    fireEvent.click(screen.getByRole('button'));
    expect(screen.getByText('<img src=x onerror=alert(1)>')).toBeTruthy();
    expect(document.querySelector('img')).toBeNull();
    expect(screen.queryAllByRole('link')).toHaveLength(0);
  });

  it('ignores malformed entries', () => {
    expect(normalizeSources(null)).toEqual([]);
    expect(normalizeSources([null, 5, {}, { title: '' }])).toEqual([]);
  });
});
