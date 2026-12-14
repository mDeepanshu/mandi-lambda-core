export interface AddAuctionTransactionDTO {
  // made by the app when the lot is entered; a lot already saved under this
  // id is skipped, so a retried POST cannot duplicate it
  auctionTransactionId?: string;
  // edit-auction only: the lot this line re-creates; its crates follow the line
  replacesAuctionTransactionId?: string;
  rate?: number | null;
  quantity?: number | null;
  bag?: number | null;
  chungi?: number | null;
  crate_count?: number | null;
  // crates issued with this lot: one crate_transaction row per entry, linked to
  // the lot by auction_transaction_id; no crate_id = the default crate
  crates?: { crate_id?: number | null; count: number }[];
  bagWiseQuantity?: number[];
}

export interface AddAuctionDto {
  // made by the app when the auction is started (see auctionTransactionId)
  auctionId?: string;
  kisanId: string;
  itemId?: string;
  // auction-level bag count: `bag` from the frontends (old-server name),
  // `total_bags` from the old server's mirror, `bagTotal` from older callers
  bag?: number | null;
  bagTotal?: number | null;
  total_bags?: number | null;
  crate_id?: number | null;
  buyItems?: AddAuctionTransactionDTO[];
  auctionDate?: string; // yyyy-MM-dd
  deviceId?: string | number | null;
}

export interface DeleteAuctionTransactionDto {
  auctionTransactionIds: string[];
}

export interface EditAuctionDTO {
  deleteAuctionTransactionDto: DeleteAuctionTransactionDto;
  addAuctionDtos: AddAuctionDto[];
  // deleted lots whose crates go too (the admin said so)
  deleteCratesOfAuctionTransactionIds?: string[];
}

// auction_create_v2's answer: what this call inserted vs. found already saved
export interface AuctionCreateResult {
  created: number;
  alreadySaved: number;
  // crate entries without a crate_id that were dropped because no crate is
  // marked is_default; the lots themselves were saved
  cratesSkipped?: number;
  auctions: {
    auctionId: string;
    transactions: { auctionTransactionId: string; status: 'CREATED' | 'ALREADY_SAVED' | 'DELETED' }[];
  }[];
}

export interface EditAuctionTransactionDTO {
  auctionTransactionId: string;
  // id for the replacement row, made by the app; makes a retried edit a no-op
  newAuctionTransactionId?: string;
  auctionDate?: string;
  vyapariId?: string;
  rate?: number;
  quantity?: number;
  bag?: number | null;
  chungi?: number;
  bagWiseQuantity?: number[];
  // EDIT CRATES: replaces the lot's crates; left out, they move with the lot
  crates?: { crate_id?: number | null; count: number }[];
}
