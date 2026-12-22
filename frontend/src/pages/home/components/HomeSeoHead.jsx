import React from 'react';
import Seo from '../../../components/Seo.jsx';
import { SITE_URL } from '../../../config.js';
import {
  HOME_SEO_PATH,
  HOME_SEO_TITLE,
  HOME_SEO_DESCRIPTION,
  HOME_SEO_IMAGE,
  homeJsonLd,
} from '../../../seo/homeSeo.js';

// Title/description/image/JSON-LD live in src/seo/homeSeo.js so vite.config.js's
// build-time <head> injection and this client render share one definition.
const HOME_JSON_LD = homeJsonLd(SITE_URL);

export default function HomeSeoHead() {
  return (
    <Seo
      title={HOME_SEO_TITLE}
      description={HOME_SEO_DESCRIPTION}
      path={HOME_SEO_PATH}
      image={HOME_SEO_IMAGE}
      jsonLd={HOME_JSON_LD}
    />
  );
}
