import { voiceInboxesForAgent } from 'dashboard/components-next/captain/agent/agentVoice';

// What the administrator is told before the one AI agent is switched off:
// the text channels where the AI answers by itself and the phone numbers whose
// calls it answers. Without any of them the switch-off needs no question.
const channelLabel = inbox => inbox?.name || `#${inbox?.id}`;
const numberLabel = inbox =>
  inbox?.phone_number || inbox?.name || `#${inbox?.id}`;

export const aiTextInboxes = inboxes =>
  (inboxes || []).filter(
    inbox =>
      inbox?.captain_ai_enabled === true &&
      inbox?.channel_type !== 'Channel::Voice'
  );

export const aiVoiceInboxes = (agents, inboxes) => {
  const seen = new Set();
  return (agents || []).flatMap(agent =>
    voiceInboxesForAgent(agent, inboxes).filter(inbox => {
      if (seen.has(inbox.id)) return false;
      seen.add(inbox.id);
      return true;
    })
  );
};

// Returns { key, params }[] of the confirmation texts that apply, in order.
export const workspaceSwitchOffWarnings = ({ agents, inboxes }) => {
  const warnings = [];
  const channels = aiTextInboxes(inboxes).map(channelLabel);
  if (channels.length) {
    warnings.push({
      key: 'CAPTAIN.WORKSPACE.CONFIRM_OFF_CHANNELS',
      params: { channels: channels.join(', ') },
    });
  }
  const numbers = aiVoiceInboxes(agents, inboxes).map(numberLabel);
  if (numbers.length) {
    warnings.push({
      key: 'CAPTAIN.WORKSPACE.CONFIRM_OFF_VOICE',
      params: { numbers: numbers.join(', ') },
    });
  }
  return warnings;
};
