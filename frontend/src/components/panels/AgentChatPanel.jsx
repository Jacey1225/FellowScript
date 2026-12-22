import React from 'react';
import { Button, Typography } from 'antd';
import { PlusOutlined, RobotOutlined } from '@ant-design/icons';
import AgentChatThread from '../AgentChatThread.jsx';
import { StarIcon } from '../askAiIcons.jsx';
import '../../styles/askai-ember.css';
import { useAgentChatPanel } from '../../context/ReaderPanelContexts.jsx';

const { Text } = Typography;

function agentLabel(agent) {
  if (agent?.name) return agent.name;
  if (!agent?.role || agent.role.startsWith('You are a spiritual')) return 'Spiritual Guide';
  const firstLine = agent.role.split('\n').find(l => l.trim());
  return (firstLine || '').slice(0, 26) || 'Agent';
}

function AgentChip({ agent, active, onClick }) {
  return (
    <button
      onClick={onClick}
      style={{
        display: 'inline-flex', alignItems: 'center', gap: '0.35rem',
        padding: '0.32rem 0.7rem', borderRadius: 100, flexShrink: 0,
        background: active ? 'rgba(255,198,26,0.2)' : 'rgba(255,198,26,0.08)',
        border: `1px solid ${active ? 'rgba(255,255,255,0.33)' : 'rgba(255,255,255,0.12)'}`,
        color: active ? 'var(--gold)' : 'rgba(242,242,242,0.65)',
        cursor: 'pointer', fontSize: '0.72rem', fontFamily: "'Inter', sans-serif",
        transition: 'background 0.15s, border-color 0.15s, color 0.15s',
        whiteSpace: 'nowrap',
      }}
    >
      <RobotOutlined style={{ fontSize: '0.68rem' }} />
      {agentLabel(agent)}
    </button>
  );
}

// Dockview panel: Agent Chat, split fully apart from Messaging. Docked
// bottom-and-wide by default (like an integrated terminal), so a horizontal
// agent switcher fits better here than the vertical list used when this was
// cramped into the shared Messaging slide-over.
export default function AgentChatPanel() {
  const {
    user, agents, agentMessages, activeAgent, agentThinking,
    onOpenAgent, onCloseAgent, onNewAgent, sendAgentMessage,
    curBook, curChapter, curVerse, allNotes, onNavigateVerse,
    askAi, onOpenAskAi, onStartAskAi,
    onRenameChat, onDeleteChat, chatEmpty, sendBlocked, chatNotice, restoredDraft, onDraftRestored,
    multiChat, chats, chatsLoading, chatsError, activeChatId, createChatError, creatingChat,
    historyError, historyLoading,
    onSelectChat, onCreateChat, onRefreshChats, onRetryHistory, onClearChatErrors,
  } = useAgentChatPanel() || {};

  // Multi-chat bundle (flag `agent_chats`); undefined keeps the legacy thread.
  const chatUi = multiChat ? {
    askAi: !!askAi,
    chats: chats || [], chatsLoading, chatsError, activeChatId, createChatError, creatingChat,
    historyError, historyLoading,
    onSelectChat, onCreateChat, onRefreshChats, onRetryHistory, onClearChatErrors,
    // Ask AI only: rename/delete and the no-chat / deleted-elsewhere states.
    ...(askAi ? {
      onRenameChat, onDeleteChat, chatEmpty, sendBlocked, chatNotice, restoredDraft, onDraftRestored,
    } : {}),
  } : undefined;

  const enabledAgents = (agents || []).filter(a => a.enabled !== false);

  return (
    <div style={{ display: 'flex', flexDirection: 'column', height: '100%', overflow: 'hidden' }}>
      {/* Ask AI is a single built-in assistant: no switcher strip. */}
      {!askAi && (
      <div style={{
        display: 'flex', alignItems: 'center', gap: '0.4rem',
        padding: '0.7rem 0.7rem', borderBottom: '1px solid rgba(255,255,255,0.072)',
        overflowX: 'auto', flexShrink: 0,
      }}>
        {enabledAgents.map(agent => (
          <AgentChip key={agent.id} agent={agent} active={activeAgent?.id === agent.id} onClick={() => onOpenAgent?.(agent)} />
        ))}
        <Button type="text" size="small" icon={<PlusOutlined />} onClick={onNewAgent}
          style={{ color: 'rgba(255,198,26,0.55)', flexShrink: 0 }}>
          New
        </Button>
      </div>
      )}

      <div style={{ flex: 1, minHeight: 0, overflow: 'hidden', display: 'flex', flexDirection: 'column' }}>
        {activeAgent ? (
          <AgentChatThread
            chatUi={chatUi}
            agent={activeAgent}
            messages={agentMessages || []}
            user={user}
            onBack={onCloseAgent}
            onSend={sendAgentMessage}
            agentThinking={agentThinking}
            curBook={curBook}
            curChapter={curChapter}
            curVerse={curVerse}
            allNotes={allNotes}
            onNavigateVerse={onNavigateVerse}
          />
        ) : (
          askAi ? (
            <div className="ai-panel"><div className="ai-empty">
              <span className="ai-avatar ai-avatar--hero"><StarIcon /></span>
              <h3>Ask about Scripture</h3>
              <p>Chat with Ask AI, your AI study companion.</p>
              <button type="button" className="ai-btn ai-btn--primary ai-btn--tall" onClick={() => (onStartAskAi || onOpenAskAi)?.()}>
                <PlusOutlined />Start a chat
              </button>
            </div></div>
          ) : (
          <div style={{ display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', height: '100%', padding: '1.2rem', textAlign: 'center', gap: '0.8rem' }}>
            <RobotOutlined style={{ fontSize: 22, color: 'rgba(255,198,26,0.35)' }} />
            <Text style={{ fontSize: '0.72rem', color: 'rgba(242,242,242,0.35)', lineHeight: 1.6 }}>
              {askAi
                ? 'Chat with Ask AI, your AI study companion.'
                : enabledAgents.length === 0
                ? 'Start a conversation with your spiritual guide.'
                : 'Choose an agent above to continue chatting.'}
            </Text>
            {askAi && (
              <Button size="small" icon={<PlusOutlined />} onClick={() => (onStartAskAi || onOpenAskAi)?.()}
                style={{ background: 'linear-gradient(135deg, var(--gold-light), var(--gold) 60%, var(--gold-dim))', border: 'none', color: 'var(--ink)', fontFamily: "'Space Grotesk', sans-serif", fontWeight: 600, borderRadius: 999 }}>
                Start a chat
              </Button>
            )}
            {!askAi && enabledAgents.length === 0 && (
              <Button size="small" icon={<PlusOutlined />} onClick={onNewAgent}
                style={{ background: 'linear-gradient(135deg, var(--gold-light), var(--gold) 60%, var(--gold-dim))', border: 'none', color: 'var(--ink)', fontFamily: "'Space Grotesk', sans-serif", fontWeight: 600, borderRadius: 999 }}>
                New Agent Chat
              </Button>
            )}
          </div>
          )
        )}
      </div>
    </div>
  );
}
