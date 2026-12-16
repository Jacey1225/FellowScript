import React from 'react';

// webp with a png fallback. Explicit width/height keep the layout from shifting.
export default function Pic({ webp, png, alt = '', width, height, className, id, loading, ...rest }) {
  return (
    <picture>
      <source srcSet={webp} type="image/webp" />
      <img id={id} className={className} src={png} alt={alt} width={width} height={height} loading={loading} decoding="async" {...rest} />
    </picture>
  );
}
