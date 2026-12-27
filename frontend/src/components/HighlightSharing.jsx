import React, { useState } from 'react';
import { Modal, Button, Switch } from 'antd';
import { useAuth } from '../context/AuthContext.jsx';
import { useHighlightSharing } from '../hooks/useHighlightSharing.js';

export const SHARING_ON_CAPTION = "Friends you've added can see the verses you highlight, their colors and reactions. Blocked users never can.";
export const SHARING_OFF_CAPTION = 'Only you can see your highlights. Past and new highlights stay private.';

const TEXT = { fontFamily: 'inherit', fontSize: '0.8rem', color: 'rgba(244,228,193,0.6)', display: 'block' };

// Account page row. Renders nothing on a server without the setting.
export function HighlightSharingSwitch({ userId }) {
  const { share, supported, loadFailed, saving, saveError, setShare } = useHighlightSharing(userId);
  if (!supported) return null;
  return (
    <div style={{ marginBottom: '1rem', paddingBottom: '1rem', borderBottom: '1px solid rgba(200,134,26,0.15)' }}>
      <label style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: '1rem', minHeight: 44, cursor: 'pointer' }}>
        <span style={{ fontSize: '0.84rem', color: 'var(--parchment)' }}>Share my highlights</span>
        <Switch
          aria-label="Share my highlights"
          checked={share === true}
          loading={saving}
          disabled={share === null || saving}
          onChange={setShare}
        />
      </label>
      {loadFailed && <span role="alert" style={TEXT}>Couldn&apos;t load this setting.</span>}
      {share !== null && <span style={TEXT}>{share ? SHARING_ON_CAPTION : SHARING_OFF_CAPTION}</span>}
      {saveError && <span role="alert" style={TEXT}>Couldn&apos;t save. Please try again.</span>}
    </div>
  );
}

// Asked once of an existing account that has never answered (server asked=false).
export default function HighlightSharingPrompt() {
  const { user } = useAuth();
  const { share, asked, supported, saving, saveError, setShare } = useHighlightSharing(user?.user_id);
  const [dismissedFor, setDismissedFor] = useState(null);
  const open = !!user && supported && share !== null && !asked && dismissedFor !== user.user_id;
  if (!open) return null;
  return (
    <Modal
      open
      centered
      closable={false}
      maskClosable={false}
      keyboard={false}
      title="Share your highlights with friends?"
      footer={[
        saveError && <Button key="later" type="text" onClick={() => setDismissedFor(user.user_id)}>Not now</Button>,
        <Button key="private" disabled={saving} onClick={() => setShare(false)}>Keep private</Button>,
        <Button key="share" type="primary" loading={saving} onClick={() => setShare(true)}>Share my highlights</Button>,
      ]}
    >
      <p>{SHARING_ON_CAPTION}</p>
      <p>Right now your highlights are private. You can change this any time on your Account page.</p>
      {saveError && <p role="alert">Couldn&apos;t save. Please try again.</p>}
    </Modal>
  );
}
