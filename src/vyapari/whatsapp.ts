import { logger } from '../common/logger';
import { NotifyVasuliBodySchemaType } from './validation';

// Port of the old server's WhatsAppServiceImpl: one Meta Cloud API template
// message per call. The templates (payment_receipt3, edit_vasuli) take five
// body parameters in this order: name, amount, date, remark, idNo.
const GRAPH_API_VERSION = 'v22.0';
const SEND_TIMEOUT_MS = 15_000;

const text = (value: unknown) => ({ type: 'text', text: value == null ? '' : String(value) });

// Returns a STRING in every case, like the old server: Meta's raw response body
// on success (the auction frontend JSON.parses it to read
// messages[0].message_status), otherwise a description of the failure. It never
// throws — a failed WhatsApp must not fail the vasuli screen.
export async function sendWhatsAppTemplate(dto: NotifyVasuliBodySchemaType): Promise<string> {
  const token = process.env.WHATSAPP_API_TOKEN;
  const phoneCode = process.env.WHATSAPP_API_PHONE_CODE;

  try {
    if (!token || !phoneCode) {
      throw new Error('WhatsApp API token / phone code not configured');
    }

    const res = await fetch(`https://graph.facebook.com/${GRAPH_API_VERSION}/${phoneCode}/messages`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${token}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        messaging_product: 'whatsapp',
        to: `91${dto.contact ?? ''}`,
        type: 'template',
        template: {
          name: dto.templateName,
          language: { code: 'en_US' },
          components: [
            {
              type: 'body',
              parameters: [text(dto.name), text(dto.message), text(dto.date), text(dto.remark), text(dto.idNo)],
            },
          ],
        },
      }),
      signal: AbortSignal.timeout(SEND_TIMEOUT_MS),
    });

    const body = await res.text();

    if (res.ok) {
      logger.info('WhatsApp template sent', { templateName: dto.templateName, vyapariId: dto.vyapariId });
      return body;
    }

    logger.warn('WhatsApp template rejected', {
      status: res.status,
      body,
      templateName: dto.templateName,
      vyapariId: dto.vyapariId,
    });
    return `API call failed with status code: ${res.status} and body:${body}`;
  } catch (e) {
    logger.error('WhatsApp template send failed', e, { templateName: dto.templateName, vyapariId: dto.vyapariId });
    return `Error occurred ${e instanceof Error ? e.message : String(e)}`;
  }
}
